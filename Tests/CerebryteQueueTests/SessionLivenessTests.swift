import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A worker whose clock is set back further than a heartbeat stays fresh, or ahead past the clock tolerance, has every
// heartbeat refused for its time before anything of it is read. One that a recent frame of the node's own session
// carried still counts toward the node's liveness, and toward nothing else (docs/spec/job-queue.md, "Node liveness").

/// How far a worker's clock is off, and what its heartbeats are refused for.
enum OffClock: Int64, CaseIterable, CustomTestStringConvertible {
  /// Set back past the 240 s a heartbeat stays fresh.
  case back = -600
  /// Ahead past the 120 s clock tolerance.
  case ahead = 300

  var testDescription: String { "\(self)" }

  var refusal: SignedObjectRejection { self == .back ? .expired : .notYetValid }
}

/// The Mac running a job, its last heartbeat taken at ``taken``, its clock then off by ``off``.
private struct OffClockScene {
  let harness: Harness
  let offer: Offer
  let taken: Int64
  let off: OffClock

  init(_ off: OffClock = .back, policy: QueuePolicy = QueuePolicy()) async throws {
    self.off = off
    harness = try Harness(policy: policy)
    offer = try await harness.running(on: Fleet.mac)
    taken = harness.clock.unixSeconds
    _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(running: running))
  }

  var running: [AttemptReference] { [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)] }

  /// The time a clock off by ``off`` reads now.
  var offNow: Int64 { harness.clock.unixSeconds + off.rawValue }

  /// `node`'s heartbeat now by a clock off by ``off``, valid 120 s, as its worker signs one: its clock `behind` the
  /// mark at ``taken`` when set back, reporting `reset` applied and the last exchange, and another capacity, none of
  /// which a credit may take. `body` replaces its body.
  func heartbeat(
    by node: String = Fleet.mac, body: Data? = nil, appliedReset reset: Data? = nil,
    signingKey: SoftwareCompositeSigningKey? = nil, lifetime: Int64 = 120, audience: String? = nil,
    epoch: UInt64 = 1
  ) throws -> Data {
    let issuedAt = offNow
    let clock = HeartbeatClock(
      state: off == .back ? .behind : .ok, highWater: off == .back ? taken : issuedAt, appliedReset: reset,
      sentAtMilliseconds: issuedAt * 1_000,
      lastExchange: HeartbeatExchange(
        sentAtMilliseconds: taken * 1_000, receivedAtMilliseconds: taken * 1_000 + 20))
    return try harness.fleet.sign(
      .heartbeat,
      body: try body
        ?? harness.fleet.encode(
          HeartbeatBody(
            capacity: Capacity(memoryBytes: 1, cpuMillis: 0, gpus: 0, macosVMSlots: 0),
            running: node == Fleet.mac ? running : [], clock: clock)),
      by: node, issuedAt: issuedAt, lifetime: lifetime, audience: audience, epoch: epoch,
      signingKey: signingKey)
  }

  /// `node`'s row: when its last heartbeat taken was issued and received, its memory and liveness.
  func node(_ id: String = Fleet.mac) throws -> String? {
    try harness.database.withConnection { connection in
      try connection.row(
        """
        SELECT last_heartbeat_issued_at || ' ' || last_heartbeat_received_at || ' ' || memory_bytes || ' ' ||
          liveness FROM nodes WHERE node_id = ?1
        """, [.text(id)]
      ) { try $0.text(0) }
    }
  }

  func attemptState() throws -> String? {
    try harness.database.withConnection { connection in
      try connection.row("SELECT state FROM attempts", []) { try $0.text(0) }
    }
  }

  func credits(_ node: String = Fleet.mac) -> Double? {
    harness.queue.metrics.value(
      MetricCatalog.nodeHeartbeatsCreditedTotal, ["node": node, "basis": "session"])
  }

  var creditNotices: [QueueNotice] {
    harness.notices.all.filter { if case .heartbeatCreditedInSession = $0 { true } else { false } }
  }

  /// Moves the coordinator's clock on by a heartbeat interval and sweeps.
  func pass() async throws {
    harness.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    try await harness.queue.sweep()
  }

  /// Holds a reset of the Mac's mark at ``taken``: its content hash, which a heartbeat taken naming it as applied
  /// would record a report of.
  func holdReset() async throws -> Data {
    let reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: taken)
    _ = try await harness.queue.holdClockReset(reset, for: Fleet.mac)
    return try SignedObject(parsing: reset).contentHash
  }

  /// Everything of the Mac a heartbeat taken would move, besides its row: its latest request and floor, its clock
  /// offset estimate, standing and samples, and the resets it has not reported.
  func untouched() throws -> Untouched {
    let offsets = harness.queue.clockOffsets
    let (latest, floor, unreported) = try harness.database.withConnection { connection in
      (
        try RequestFloorStore.latest(of: Fleet.mac, in: connection),
        try RequestFloorStore.floor(of: Fleet.mac, in: connection),
        try connection.unreportedClockResets(of: Fleet.mac).count
      )
    }
    return Untouched(
      latest: latest, floor: floor, unreported: unreported, standing: offsets.standing(of: Fleet.mac),
      figures: offsets.figures(of: Fleet.mac),
      samples: harness.queue.metrics.series(MetricCatalog.nodeClockSamplesTotal),
      standings: harness.queue.metrics.series(MetricCatalog.nodeClockStanding))
  }

  struct Untouched: Equatable {
    let latest: Int64?
    let floor: Int64?
    let unreported: Int
    let standing: ClockStanding?
    let figures: ClockOffsetFigures?
    let samples: [[String: String]: Double]
    let standings: [[String: String]: Double]
  }
}

@Test(.timeLimit(.minutes(1))) func aSessionFrameIsRecentForAsLongAsAHeartbeatStaysFresh() {
  #expect(JobObjects.heartbeatFreshness == .seconds(240))
}

/// Off its clock past the lost window, the Mac's heartbeats are each refused for their time but credited, as a recent
/// frame of its own session carried them: it stays alive and its attempt runs on. Nothing else of them is taken: not
/// the capacity, the time of the last heartbeat, the node's latest request or floor, the attempts listed, the clock
/// offset's estimate, standing or samples, nor the reset they report applied.
@Test(.timeLimit(.minutes(1)), arguments: OffClock.allCases)
func aNodeOffItsClockStaysAliveOnItsSessionAndNothingElseMoves(_ off: OffClock) async throws {
  let scene = try await OffClockScene(off)
  let harness = scene.harness
  let reset = try await scene.holdReset()
  let untouched = try scene.untouched()
  #expect(untouched.standing == .ok)
  #expect(untouched.unreported == 1)
  var credited = 0
  while harness.clock.unixSeconds - scene.taken <= QueuePolicy().nodeLostAfter + JobObjects.heartbeatInterval
  {
    try await scene.pass()
    let heartbeat = try scene.heartbeat(appliedReset: reset)
    await expectRejection(.object(off.refusal)) {
      try await harness.queue.heartbeat(heartbeat, inRecentFrameOf: Fleet.mac)
    }
    credited += 1
    try await harness.queue.sweep()
    let now = harness.clock.unixSeconds
    #expect(try scene.node() == "\(scene.taken) \(now) \(Fleet.defaultCapacity.memoryBytes) alive")
    #expect(try scene.attemptState() == "running")
  }
  #expect(harness.clock.unixSeconds - scene.taken > QueuePolicy().nodeLostAfter)
  #expect(try scene.untouched() == untouched)
  #expect(scene.credits() == Double(credited))
  #expect(scene.creditNotices.count == credited)
  #expect(
    scene.creditNotices.last
      == .heartbeatCreditedInSession(node: Fleet.mac, issuedAt: scene.offNow, reason: off.refusal.rawValue))
  #expect(
    harness.queue.metrics.series(MetricCatalog.nodeHeartbeatsCreditedTotal).keys.map { $0["basis"] }
      == ["session"])
}

/// The credit never reads the heartbeat's body: one whose body is no heartbeat at all, which no check reached, is
/// credited as any other.
@Test(.timeLimit(.minutes(1)), arguments: ["not a heartbeat", "{}"])
func aSessionCreditReadsNothingOfTheHeartbeatsBody(_ body: String) async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  try await scene.pass()
  let heartbeat = try scene.heartbeat(body: Data(body.utf8))
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(heartbeat, inRecentFrameOf: Fleet.mac)
  }
  #expect(scene.credits() == 1)
  #expect(
    try scene.node()
      == "\(scene.taken) \(harness.clock.unixSeconds) \(Fleet.defaultCapacity.memoryBytes) alive")
}

/// A heartbeat counts only for the session's peer, and only when the peer signed it: another node's heartbeat in the
/// Mac's session, the Mac's in another node's, or one under the Mac's name signed by another key, credits neither.
@Test(.timeLimit(.minutes(1))) func aSessionCreditsOnlyAHeartbeatItsPeerSigned() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(by: Fleet.otherMac))
  try await scene.pass()
  let rows = (try scene.node(), try scene.node(Fleet.otherMac))
  let others: [(Data, String, SignedObjectRejection)] = [
    (try scene.heartbeat(by: Fleet.otherMac), Fleet.mac, .expired),
    (try scene.heartbeat(), Fleet.otherMac, .expired),
    (try scene.heartbeat(signingKey: try SoftwareCompositeSigningKey()), Fleet.mac, .invalidSignature),
    (try scene.heartbeat(signingKey: harness.fleet.key(Fleet.otherMac)), Fleet.mac, .invalidSignature),
  ]
  for (heartbeat, peer, refusal) in others {
    await expectRejection(.object(refusal)) {
      try await harness.queue.heartbeat(heartbeat, inRecentFrameOf: peer)
    }
  }
  #expect(harness.queue.metrics.series(MetricCatalog.nodeHeartbeatsCreditedTotal).isEmpty)
  #expect(scene.creditNotices.isEmpty)
  #expect(try (scene.node(), scene.node(Fleet.otherMac)) == rows)
}

/// A heartbeat refused for anything but its time credits nothing, whatever frame carried it: a copy of the last one
/// taken, a stale one, one for another audience or a left epoch, or one whose lifetime is too long, which is refused
/// for that before its time.
enum OtherRefusal: String, CaseIterable, CustomTestStringConvertible {
  case replayed, stale, wrongAudience, staleEpoch, lifetimeTooLong

  var testDescription: String { rawValue }
}

@Test(.timeLimit(.minutes(1)), arguments: OtherRefusal.allCases)
func aHeartbeatRefusedForAnythingButItsTimeCreditsNothing(_ other: OtherRefusal) async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  let copy = try harness.fleet.heartbeat(running: scene.running)
  _ = try await harness.queue.heartbeat(copy)
  try await scene.pass()
  let row = try scene.node()
  let (heartbeat, refusal): (Data, QueueRejection) =
    switch other {
    case .replayed: (copy, .object(.replayed))
    case .stale:
      (try harness.fleet.heartbeat(running: scene.running, issuedAt: scene.taken - 1), .staleHeartbeat)
    case .wrongAudience: (try scene.heartbeat(audience: "workers"), .object(.wrongAudience))
    case .staleEpoch: (try scene.heartbeat(epoch: 0), .object(.staleEpoch))
    case .lifetimeTooLong: (try scene.heartbeat(lifetime: 121), .object(.lifetimeTooLong))
    }
  await expectRejection(refusal) { try await harness.queue.heartbeat(heartbeat, inRecentFrameOf: Fleet.mac) }
  #expect(scene.credits() == nil)
  #expect(scene.creditNotices.isEmpty)
  #expect(try scene.node() == row)
}

/// A heartbeat no recent frame of a session carried, as one outside a session, or in a frame that came too long
/// after its session's last, credits nothing: the node is suspect, then lost, on time.
@Test(.timeLimit(.minutes(1))) func withoutARecentFrameAHeartbeatRefusedForItsTimeCreditsNothing()
  async throws
{
  let scene = try await OffClockScene()
  let harness = scene.harness
  var liveness: [String] = []
  for _ in 0..<13 {
    try await scene.pass()
    let heartbeat = try scene.heartbeat()
    await expectRejection(.object(.expired)) { try await harness.queue.heartbeat(heartbeat) }
    try await harness.queue.sweep()
    liveness.append(String(try scene.node()?.split(separator: " ").last ?? ""))
  }
  #expect(liveness.prefix(4) == ["alive", "alive", "alive", "alive"])
  #expect(liveness[4] == "suspect")
  #expect(liveness.last == "lost")
  #expect(try scene.attemptState() == "lost")
  #expect(scene.credits() == nil)
}

/// A node already lost stays lost until a heartbeat is taken, and one never heard is not made known: neither is
/// credited, counted or logged.
@Test(.timeLimit(.minutes(1))) func aLostOrUnknownNodeIsCreditedNothing() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  for _ in 0..<13 { try await scene.pass() }
  let lost = try scene.node()
  #expect(lost?.hasSuffix(" lost") == true)
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
  }
  #expect(try scene.node() == lost)
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(try scene.heartbeat(by: Fleet.linux), inRecentFrameOf: Fleet.linux)
  }
  #expect(try scene.node(Fleet.linux) == nil)
  #expect(harness.queue.metrics.series(MetricCatalog.nodeHeartbeatsCreditedTotal).isEmpty)
  #expect(scene.creditNotices.isEmpty)
}

/// What can take a node's standing to heartbeat away in the roster held now, which the verifier never reached for a
/// heartbeat refused for its time. A session lives on past its peer's expiry.
enum LostStanding: String, CaseIterable, CustomTestStringConvertible {
  case suspended, revoked, expired, withoutTheGrant

  var testDescription: String { rawValue }

  func apply(to document: inout RosterDocument, at now: Int64) {
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      switch self {
      case .suspended: document.identities[index].status = .suspended
      case .revoked: document.identities[index].status = .revoked
      case .expired: document.identities[index].expires = now - 1
      case .withoutTheGrant: document.identities[index].bindings = []
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: LostStanding.allCases)
func aNodeThatMayNotHeartbeatNowIsCreditedNothing(_ standing: LostStanding) async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  try await scene.pass()
  let now = harness.clock.unixSeconds
  let next = try harness.fleet.successor(of: try #require(harness.roster.current).roster) {
    standing.apply(to: &$0, at: now)
  }
  harness.roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: next.document.epoch))
  let row = try scene.node()
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
  }
  #expect(scene.credits() == nil)
  #expect(try scene.node() == row)
}

/// The signatures of a heartbeat refused for its time verified under the roster held as it was checked; one adopted
/// before its credit may have changed its signer's entry, so it credits nothing.
@Test(.timeLimit(.minutes(1))) func aRosterAdoptedSinceTheCheckLeavesNothingToCredit() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  try await scene.pass()
  let checked = try #require(harness.roster.current).roster
  let next = try harness.fleet.successor(of: checked) { _ in }
  harness.roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: next.document.epoch))
  let row = try scene.node()
  let object = try SignedObject(parsing: try scene.heartbeat())
  for roster in [checked, next] {
    await harness.queue.creditFromSession(
      object.header, signedBy: object.signatures.map(\.signer), refusedFor: .expired, verifiedUnder: roster,
      peer: Fleet.mac)
  }
  #expect(scene.credits() == 1)
  #expect(try scene.node() != row)
}

/// A credit keeps a suspect node from being lost, but only a heartbeat taken makes it alive again.
@Test(.timeLimit(.minutes(1))) func aSessionCreditKeepsASuspectNodeFromLostButDoesNotMakeItAlive()
  async throws
{
  let scene = try await OffClockScene()
  let harness = scene.harness
  harness.clock.advance(by: TimeInterval(QueuePolicy().nodeSuspectAfter + 1))
  try await harness.queue.sweep()
  #expect(try scene.node()?.hasSuffix(" suspect") == true)
  for _ in 0..<12 {
    try await scene.pass()
    await expectRejection(.object(.expired)) {
      try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
    }
    try await harness.queue.sweep()
    #expect(try scene.node()?.hasSuffix(" suspect") == true)
  }
  #expect(harness.clock.unixSeconds - scene.taken > QueuePolicy().nodeLostAfter)
  #expect(try scene.attemptState() == "running")
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(running: scene.running))
  #expect(try scene.node()?.hasSuffix(" alive") == true)
}

/// A credit makes no offer: a job queued meanwhile waits for the node's next claim.
@Test(.timeLimit(.minutes(1))) func aSessionCreditMakesNoOffer() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  let queued = try await harness.submit()
  try await scene.pass()
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
  }
  #expect(scene.credits() == 1)
  #expect(try await harness.queue.job(queued.jobID, for: Fleet.laptop).state == .queued)
}

/// A credit that cannot be recorded is counted and logged as a failure, and the heartbeat is refused for its time all
/// the same.
@Test(.timeLimit(.minutes(1))) func aSessionCreditThatFailsLeavesTheRefusal() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  try await scene.pass()
  try harness.database.withConnection { connection in
    try connection.execute(
      """
      CREATE TEMP TRIGGER refuse_credit BEFORE UPDATE OF last_heartbeat_received_at ON main.nodes
      BEGIN SELECT RAISE(ABORT, 'refused'); END
      """)
  }
  let row = try scene.node()
  await expectRejection(.object(.expired)) {
    try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
  }
  #expect(try scene.node() == row)
  #expect(scene.credits() == nil)
  #expect(
    harness.queue.metrics.value(MetricCatalog.nodeHeartbeatCreditFailuresTotal, ["node": Fleet.mac]) == 1)
  #expect(harness.notices.all.contains(.heartbeatCreditFailed(node: Fleet.mac, reason: "store_unavailable")))
}

// MARK: The alert

private func livenessAlerts(_ harness: Harness) -> [QueueAlert] {
  harness.alerts.all.filter { if case .nodeLivenessCredited = $0 { true } else { false } }
}

private func livenessCleared(_ harness: Harness) -> [QueueNotice] {
  harness.notices.all.filter { if case .nodeLivenessCreditedCleared = $0 { true } else { false } }
}

private func creditedNodes(_ harness: Harness) -> Double? {
  harness.queue.metrics.value(MetricCatalog.nodeLivenessCreditedNodes)
}

/// Credited past the lost window, a node would be lost but for the credits: `node_liveness_credited` is raised for it
/// once, and counted, until a heartbeat is taken from it, which clears it. Credited past the window again, it is raised
/// again.
@Test(.timeLimit(.minutes(1))) func aNodeAliveOnCreditsIsRaisedOnceUntilAHeartbeatIsTaken() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  #expect(creditedNodes(harness) == 0)
  for _ in 0..<16 {
    try await scene.pass()
    await expectRejection(.object(.expired)) {
      try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
    }
    #expect(creditedNodes(harness) == (harness.clock.unixSeconds - scene.taken > 180 ? 1 : 0))
  }
  #expect(
    livenessAlerts(harness) == [
      .nodeLivenessCredited(node: Fleet.mac, silentSeconds: 195, lostAfterSeconds: 180)
    ])
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(running: scene.running))
  #expect(
    livenessCleared(harness) == [.nodeLivenessCreditedCleared(node: Fleet.mac, reason: .heartbeatTaken)])
  #expect(creditedNodes(harness) == 0)
  let taken = harness.clock.unixSeconds
  for _ in 0..<13 {
    try await scene.pass()
    await expectRejection(.object(.expired)) {
      try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
    }
  }
  #expect(
    livenessAlerts(harness).last
      == .nodeLivenessCredited(
        node: Fleet.mac, silentSeconds: harness.clock.unixSeconds - taken, lostAfterSeconds: 180))
  #expect(livenessAlerts(harness).count == 2)
  #expect(creditedNodes(harness) == 1)
}

/// A node raised alive on credits whose credits stop is lost on time, which clears it.
@Test(.timeLimit(.minutes(1))) func aNodeAliveOnCreditsThatIsLostIsCleared() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  for _ in 0..<13 {
    try await scene.pass()
    await expectRejection(.object(.expired)) {
      try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
    }
  }
  try await harness.queue.sweep()
  #expect(livenessAlerts(harness).count == 1)
  for _ in 0..<13 { try await scene.pass() }
  #expect(try scene.node()?.hasSuffix(" lost") == true)
  #expect(livenessCleared(harness) == [.nodeLivenessCreditedCleared(node: Fleet.mac, reason: .nodeLost)])
  #expect(creditedNodes(harness) == 0)
  #expect(livenessAlerts(harness).count == 1)
}

/// A node credited for less than the lost window, then heard again, would never have been lost: nothing is raised.
@Test(.timeLimit(.minutes(1))) func aNodeCreditedWithinTheLostWindowRaisesNothing() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  for _ in 0..<11 {
    try await scene.pass()
    await expectRejection(.object(.expired)) {
      try await harness.queue.heartbeat(try scene.heartbeat(), inRecentFrameOf: Fleet.mac)
    }
  }
  _ = try await harness.queue.heartbeat(try harness.fleet.heartbeat(running: scene.running))
  for _ in 0..<13 { try await scene.pass() }
  #expect(livenessAlerts(harness).isEmpty)
  #expect(livenessCleared(harness).isEmpty)
  #expect(creditedNodes(harness) == 0)
}

/// A node kept alive by credits on its signed mark is raised as one kept by its session is.
@Test(.timeLimit(.minutes(1))) func aNodeAliveOnMarkCreditsIsRaisedToo() async throws {
  let scene = try await OffClockScene()
  let harness = scene.harness
  for _ in 0..<13 {
    try await scene.pass()
    let issuedAt = harness.clock.unixSeconds - 200
    let heartbeat = try harness.fleet.sign(
      .heartbeat,
      body: try harness.fleet.encode(
        HeartbeatBody(
          capacity: Fleet.defaultCapacity, running: scene.running,
          clock: HeartbeatClock(state: .behind, highWater: scene.taken, sentAtMilliseconds: issuedAt * 1_000))
      ),
      by: Fleet.mac, issuedAt: issuedAt, lifetime: 120)
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  }
  try await harness.queue.sweep()
  #expect(
    livenessAlerts(harness) == [
      .nodeLivenessCredited(node: Fleet.mac, silentSeconds: 195, lostAfterSeconds: 180)
    ])
  #expect(creditedNodes(harness) == 1)
}

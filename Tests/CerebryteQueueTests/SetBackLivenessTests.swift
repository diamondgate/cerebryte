import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// A worker whose clock is set back keeps heartbeating, signed at its raw time, and each heartbeat is refused
// `stale_heartbeat` until its clock passes the last one taken. One whose signed `clock` shows the set-back, its
// guard `behind` a mark at or past the last heartbeat taken, still counts toward the node's liveness, and toward
// nothing else (docs/spec/job-queue.md, "Node liveness").

/// How far the Mac's clock is set back: past the 180 s lost window, within the 240 s a heartbeat stays fresh.
private let back: Int64 = 200

/// The Mac running a job, its last heartbeat taken at ``taken`` with its mark there, its clock then set back.
private struct SetBack {
  let harness: Harness
  let offer: Offer
  let taken: Int64

  init(trust: Fleet.Trust = .development, policy: QueuePolicy = QueuePolicy()) async throws {
    harness = try Harness(trust: trust, policy: policy)
    offer = try await harness.running(on: Fleet.mac)
    taken = harness.clock.unixSeconds
    _ = try await harness.queue.heartbeat(
      try heartbeat(
        issuedAt: taken,
        clock: HeartbeatClock(state: .ok, highWater: taken, sentAtMilliseconds: taken * 1_000)))
  }

  var running: [AttemptReference] { [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)] }

  /// A heartbeat signed by `node` as its worker signs one, valid 120 s, listing the attempt it runs.
  func heartbeat(
    by node: String = Fleet.mac, issuedAt: Int64, clock: HeartbeatClock,
    capacity: Capacity = Fleet.defaultCapacity, signingKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try harness.fleet.sign(
      .heartbeat,
      body: try harness.fleet.encode(
        HeartbeatBody(capacity: capacity, running: node == Fleet.mac ? running : [], clock: clock)),
      by: node, issuedAt: issuedAt, lifetime: 120, signingKey: signingKey)
  }

  /// When a clock ``back`` behind signs a heartbeat now, Unix milliseconds: the start of its second.
  var sentAt: Int64 { (harness.clock.unixSeconds - back) * 1_000 }

  /// The Mac's heartbeat now, by a clock ``back`` behind, its guard `behind` the mark at ``taken``. It reports
  /// the times of an exchange, which a credit must leave alone.
  func setBack() throws -> Data {
    try setBack(
      clock: HeartbeatClock(
        state: .behind, highWater: taken, sentAtMilliseconds: sentAt,
        lastExchange: HeartbeatExchange(
          sentAtMilliseconds: taken * 1_000, receivedAtMilliseconds: taken * 1_000 + 20)))
  }

  /// `node`'s heartbeat now, by a clock ``back`` behind, reporting `clock` and another capacity, which a credit must
  /// leave alone.
  func setBack(by node: String = Fleet.mac, clock: HeartbeatClock) throws -> Data {
    try heartbeat(
      by: node, issuedAt: harness.clock.unixSeconds - back, clock: clock,
      capacity: Capacity(memoryBytes: 1, cpuMillis: 0, gpus: 0, macosVMSlots: 0))
  }

  /// The node's row: when its last heartbeat taken was issued and received, its memory and liveness.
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
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatsCreditedTotal, ["node": node])
  }

  var creditNotices: [QueueNotice] {
    harness.notices.all.filter { if case .heartbeatCredited = $0 { true } else { false } }
  }

  /// Moves the coordinator's clock on by a heartbeat interval and sweeps.
  func pass() async throws {
    harness.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    try await harness.queue.sweep()
  }
}

/// Set back past the lost window, the Mac's heartbeats are each refused `stale_heartbeat` but credited: it stays
/// alive and its attempt runs on. Nothing else of them is taken: not the capacity, the time of the last heartbeat,
/// the node's latest request, the attempts listed, nor the clock offset's estimate. Once its clock passes the last
/// heartbeat taken, its heartbeats are taken again.
@Test(.timeLimit(.minutes(1))) func aWorkerSetBackStaysAliveOnItsSignedMarkAndNothingElseIsTaken()
  async throws
{
  let setBack = try await SetBack()
  let harness = setBack.harness
  let latest = try harness.database.withConnection { try RequestFloorStore.latest(of: Fleet.mac, in: $0) }
  let samples = harness.queue.metrics.series(MetricCatalogue.nodeClockSamplesTotal)
  var credited = 0
  while harness.clock.unixSeconds + JobObjects.heartbeatInterval - back < setBack.taken {
    try await setBack.pass()
    let now = harness.clock.unixSeconds
    let heartbeat = try setBack.setBack()
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
    credited += 1
    try await harness.queue.sweep()
    #expect(try setBack.node() == "\(setBack.taken) \(now) \(Fleet.defaultCapacity.memoryBytes) alive")
    #expect(try setBack.attemptState() == "running")
  }
  #expect(harness.clock.unixSeconds - setBack.taken > QueuePolicy().nodeLostAfter)
  #expect(setBack.credits() == Double(credited))
  #expect(setBack.creditNotices.count == credited)
  #expect(
    setBack.creditNotices.last
      == .heartbeatCredited(
        node: Fleet.mac, issuedAt: harness.clock.unixSeconds - back, lastTaken: setBack.taken,
        highWater: setBack.taken))
  #expect(
    try harness.database.withConnection { try RequestFloorStore.latest(of: Fleet.mac, in: $0) } == latest)
  #expect(harness.queue.metrics.series(MetricCatalogue.nodeClockSamplesTotal) == samples)

  try await setBack.pass()
  let issuedAt = harness.clock.unixSeconds - back
  #expect(issuedAt > setBack.taken)
  let reply = try await harness.queue.heartbeat(
    try setBack.heartbeat(
      issuedAt: issuedAt,
      clock: HeartbeatClock(state: .ok, highWater: issuedAt, sentAtMilliseconds: issuedAt * 1_000)))
  #expect(reply.attempts.count == 1)
  #expect(
    try setBack.node()
      == "\(issuedAt) \(harness.clock.unixSeconds) \(Fleet.defaultCapacity.memoryBytes) alive")
  #expect(setBack.credits() == Double(credited))
}

/// A copy of a credited heartbeat, its bytes or their mirror, is a repeat, and counts for nothing again.
@Test(.timeLimit(.minutes(1))) func aCopyOfAHeartbeatCreditsNothing() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  try await setBack.pass()
  let heartbeat = try setBack.setBack()
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  let received = try setBack.node()
  try await setBack.pass()
  for copy in [heartbeat, try mirrored(heartbeat)] {
    await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(copy) }
  }
  #expect(setBack.credits() == 1)
  #expect(try setBack.node() == received)
}

/// A copy of the heartbeat last taken, sent while the node is set back, is a repeat and counts for nothing.
@Test(.timeLimit(.minutes(1))) func aCopyOfTheLastHeartbeatTakenCreditsNothing() async throws {
  let harness = try Harness()
  let taken = try harness.fleet.heartbeat(issuedAt: harness.clock.unixSeconds)
  _ = try await harness.queue.heartbeat(taken)
  harness.clock.advance(by: 15)
  await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(taken) }
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac]) == nil)
}

/// What a stale heartbeat's `clock` may say that does not show its node set back since the last heartbeat taken.
enum UnprovenSetBack: String, CaseIterable, CustomTestStringConvertible {
  /// `ok`: a heartbeat signed before the last taken and delivered late.
  case ok
  case unconfirmed
  case quarantined
  /// `behind` or `holding` a mark lower than the last heartbeat taken: the guard did not see that time, so this
  /// clock never showed it.
  case behindALowerMark
  case holdingALowerMark

  var testDescription: String { rawValue }

  /// The clock of a heartbeat signed at `sentAt`, Unix milliseconds, after the last taken at `taken`.
  func clock(taken: Int64, sentAt: Int64) -> HeartbeatClock {
    let (state, mark): (HeartbeatClockState, Int64) =
      switch self {
      case .ok: (.ok, taken)
      case .unconfirmed: (.unconfirmed, taken)
      case .quarantined: (.quarantined, taken)
      case .behindALowerMark: (.behind, taken - 1)
      case .holdingALowerMark: (.holding, taken - 1)
      }
    return HeartbeatClock(state: state, highWater: mark, sentAtMilliseconds: sentAt)
  }
}

/// A stale heartbeat whose signed `clock` does not show its node set back since the last heartbeat taken is refused
/// as before, and credited nothing: the node is suspect, then lost, on time.
@Test(.timeLimit(.minutes(1)), arguments: UnprovenSetBack.allCases)
func aStaleHeartbeatThatShowsNoSetBackCreditsNothing(_ unproven: UnprovenSetBack) async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  var liveness: [String] = []
  for _ in 0..<13 {
    try await setBack.pass()
    let heartbeat = try setBack.setBack(clock: unproven.clock(taken: setBack.taken, sentAt: setBack.sentAt))
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
    try await harness.queue.sweep()
    liveness.append(String(try setBack.node()?.split(separator: " ").last ?? ""))
  }
  #expect(liveness.prefix(4) == ["alive", "alive", "alive", "alive"])
  #expect(liveness[4] == "suspect")
  #expect(liveness.last == "lost")
  #expect(try setBack.attemptState() == "lost")
  #expect(setBack.credits() == nil)
  #expect(setBack.creditNotices.isEmpty)
}

/// A heartbeat claiming the Mac's identity but signed with another key, or by another node's key, is refused for its
/// signature, so its mark, however it reads, credits nothing. Nor does one set back so far it has expired by the
/// coordinator's clock, which a copy could not be told from.
@Test(.timeLimit(.minutes(1))) func aForgedOrExpiredSetBackCreditsNothing() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  try await setBack.pass()
  let received = try setBack.node()
  let issuedAt = harness.clock.unixSeconds - back
  let clock = HeartbeatClock(state: .behind, highWater: setBack.taken, sentAtMilliseconds: issuedAt * 1_000)
  for key in [try SoftwareCompositeSigningKey(), harness.fleet.key(Fleet.otherMac)] {
    let forged = try setBack.heartbeat(issuedAt: issuedAt, clock: clock, signingKey: key)
    await expectRejection(.object(.invalidSignature)) { try await harness.queue.heartbeat(forged) }
  }
  let expiredAt = harness.clock.unixSeconds - 120 - SignedObjectVerifier.clockTolerance - 1
  let expired = try setBack.heartbeat(
    issuedAt: expiredAt,
    clock: HeartbeatClock(state: .behind, highWater: setBack.taken, sentAtMilliseconds: expiredAt * 1_000))
  await expectRejection(.object(.expired)) { try await harness.queue.heartbeat(expired) }
  #expect(setBack.credits() == nil)
  #expect(try setBack.node() == received)
}

/// One node's set-back credits only that node: another's silence still makes it suspect and lost, and a heartbeat
/// can speak for no node but its signer.
@Test(.timeLimit(.minutes(1))) func aSetBackCreditsOnlyItsOwnNode() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  let otherTaken = harness.clock.unixSeconds
  _ = try await harness.queue.heartbeat(
    try setBack.heartbeat(
      by: Fleet.otherMac, issuedAt: otherTaken,
      clock: HeartbeatClock(state: .ok, highWater: otherTaken, sentAtMilliseconds: otherTaken * 1_000)))
  for _ in 0..<13 {
    try await setBack.pass()
    let heartbeat = try setBack.setBack(
      by: Fleet.otherMac,
      clock: HeartbeatClock(state: .behind, highWater: otherTaken, sentAtMilliseconds: setBack.sentAt))
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
    try await harness.queue.sweep()
  }
  #expect(setBack.credits(Fleet.otherMac) == 13)
  #expect(setBack.credits(Fleet.mac) == nil)
  #expect(try setBack.node(Fleet.otherMac)?.hasSuffix(" alive") == true)
  #expect(try setBack.node(Fleet.mac)?.hasSuffix(" lost") == true)
  #expect(try setBack.attemptState() == "lost")
}

/// A credit keeps a node already suspect from being lost, but only a heartbeat taken makes it alive again: what
/// the node runs is settled only by one the coordinator can act on.
@Test(.timeLimit(.minutes(1))) func aCreditKeepsASuspectNodeFromLostButDoesNotMakeItAlive() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  harness.clock.advance(by: TimeInterval(QueuePolicy().nodeSuspectAfter + 1))
  try await harness.queue.sweep()
  #expect(try setBack.node()?.hasSuffix(" suspect") == true)
  while harness.clock.unixSeconds + JobObjects.heartbeatInterval - back < setBack.taken {
    try await setBack.pass()
    let heartbeat = try setBack.setBack()
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
    try await harness.queue.sweep()
    #expect(try setBack.node()?.hasSuffix(" suspect") == true)
  }
  #expect(harness.clock.unixSeconds - setBack.taken > QueuePolicy().nodeLostAfter)
  #expect(try setBack.attemptState() == "running")
  try await setBack.pass()
  let issuedAt = harness.clock.unixSeconds - back
  #expect(issuedAt > setBack.taken)
  _ = try await harness.queue.heartbeat(
    try setBack.heartbeat(
      issuedAt: issuedAt,
      clock: HeartbeatClock(state: .ok, highWater: issuedAt, sentAtMilliseconds: issuedAt * 1_000)))
  #expect(try setBack.node()?.hasSuffix(" alive") == true)
}

/// A node set back claims nothing while it is: its worker's guard holds every claim (the worker's own tests), and
/// the coordinator offers work only to a claim. The credit itself gives no offer, and a job queued meanwhile waits
/// for the node's next claim.
@Test(.timeLimit(.minutes(1))) func aCreditGivesNoOfferAndChangesNoStanding() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  let queued = try await harness.submit()
  let standing = harness.queue.metrics.series(MetricCatalogue.nodeClockStanding)
  try await setBack.pass()
  let heartbeat = try setBack.setBack()
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  #expect(try await harness.queue.job(queued.jobID, for: Fleet.laptop).state == .queued)
  #expect(harness.queue.metrics.series(MetricCatalogue.nodeClockStanding) == standing)
  #expect(setBack.credits() == 1)
}

/// A node already lost is lost until a heartbeat is taken: a set-back heartbeat counts nothing toward it, and is
/// neither counted nor logged, nor makes its last heartbeat look any younger.
@Test(.timeLimit(.minutes(1))) func aLostNodeIsCreditedNothing() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  for _ in 0..<13 { try await setBack.pass() }
  let lost = try setBack.node()
  #expect(lost?.hasSuffix(" lost") == true)
  let heartbeat = try setBack.setBack()
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  #expect(try setBack.node() == lost)
  #expect(setBack.credits() == nil)
  #expect(setBack.creditNotices.isEmpty)
}

/// A credit that cannot be recorded leaves the refusal as it was: `stale_heartbeat`, with the reset held for the
/// node's mark relayed in it. The failure is counted and logged, and rolled back whole, its replay record with it:
/// the same bytes sent again, once the store works, are credited.
@Test(.timeLimit(.minutes(1))) func aCreditThatFailsLeavesTheRefusalAndItsRelayedReset() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  try await setBack.pass()
  let reset = try harness.fleet.clockReset(for: Fleet.mac, replaces: setBack.taken)
  _ = try await harness.queue.holdClockReset(reset, for: Fleet.mac)
  try harness.database.withConnection { connection in
    try connection.execute(
      """
      CREATE TEMP TRIGGER refuse_credit BEFORE UPDATE OF last_heartbeat_received_at ON main.nodes
      BEGIN SELECT RAISE(ABORT, 'refused'); END
      """)
  }
  let received = try setBack.node()
  let heartbeat = try setBack.setBack()
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  #expect(await harness.queue.clockReset(forRefused: heartbeat, .staleHeartbeat) == reset)
  #expect(try setBack.node() == received)
  #expect(setBack.credits() == nil)
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatCreditFailuresTotal, ["node": Fleet.mac]) == 1)
  #expect(
    harness.notices.all.contains {
      if case .heartbeatCreditFailed(node: Fleet.mac, _) = $0 { true } else { false }
    })
  try harness.database.withConnection { try $0.execute("DROP TRIGGER refuse_credit") }
  await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
  #expect(setBack.credits() == 1)
  #expect(try setBack.node() != received)
}

/// A set-back heartbeat that expires between its check and the credit's commit is like a copy recorded first:
/// refused `stale_heartbeat`, credited nothing, and no failure.
@Test(.timeLimit(.minutes(1))) func aSetBackThatExpiresBeforeItsCreditCommitsIsNoFailure() async throws {
  let setBack = try await SetBack()
  let harness = setBack.harness
  try await setBack.pass()
  let received = try setBack.node()
  let heartbeat = try setBack.setBack()
  let request = try harness.checked(heartbeat, as: .heartbeat, body: HeartbeatBody.self)
  // Signed `back` ago for 120 s, it is fresh for 120 s past its expiry: 40 s more.
  harness.clock.advance(by: TimeInterval(120 + SignedObjectVerifier.clockTolerance - back + 1))
  await expectRejection(.staleHeartbeat) {
    try await harness.queue.heartbeat(request, listing: request.body.running)
  }
  #expect(try setBack.node() == received)
  #expect(setBack.credits() == nil)
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatCreditFailuresTotal, ["node": Fleet.mac]) == nil)
  #expect(
    !harness.notices.all.contains { if case .heartbeatCreditFailed = $0 { true } else { false } })
}

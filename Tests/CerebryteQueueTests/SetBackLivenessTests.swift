import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
@_spi(Testing) import CerebryteStorage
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
      try heartbeat(issuedAt: taken, clock: HeartbeatClock(state: .ok, highWater: taken)))
  }

  var running: [AttemptReference] { [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)] }

  /// A heartbeat signed by `node` as its worker signs one, valid 120 s, listing the attempt it runs.
  func heartbeat(
    by node: String = Fleet.mac, issuedAt: Int64, clock: HeartbeatClock?,
    capacity: Capacity = Fleet.defaultCapacity, signingKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try harness.fleet.sign(
      .heartbeat,
      body: try harness.fleet.encode(
        HeartbeatBody(capacity: capacity, running: node == Fleet.mac ? running : [], clock: clock)),
      by: node, issuedAt: issuedAt, lifetime: 120, signingKey: signingKey)
  }

  /// The Mac's heartbeat now, by a clock ``back`` behind, its guard `behind` the mark at ``taken``. It reports
  /// the times of an exchange, which a credit must leave alone.
  func setBack() throws -> Data {
    let issuedAt = harness.clock.unixSeconds - back
    return try setBack(
      clock: HeartbeatClock(
        state: .behind, highWater: taken, sentAtMilliseconds: issuedAt * 1_000,
        lastExchange: HeartbeatExchange(
          sentAtMilliseconds: taken * 1_000, receivedAtMilliseconds: taken * 1_000 + 20)))
  }

  /// `node`'s heartbeat now, by a clock ``back`` behind, reporting `clock` and another capacity, which a credit must
  /// leave alone.
  func setBack(by node: String = Fleet.mac, clock: HeartbeatClock?) throws -> Data {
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
    try setBack.heartbeat(issuedAt: issuedAt, clock: HeartbeatClock(state: .ok, highWater: issuedAt)))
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
  let taken = try harness.fleet.heartbeat(
    issuedAt: harness.clock.unixSeconds,
    clock: HeartbeatClock(state: .ok, highWater: harness.clock.unixSeconds))
  _ = try await harness.queue.heartbeat(taken)
  harness.clock.advance(by: 15)
  await expectRejection(.object(.replayed)) { try await harness.queue.heartbeat(taken) }
  #expect(
    harness.queue.metrics.value(MetricCatalogue.nodeHeartbeatsCreditedTotal, ["node": Fleet.mac]) == nil)
}

/// What a stale heartbeat's `clock` may say that does not show its node set back since the last heartbeat taken.
enum UnprovenSetBack: String, CaseIterable, CustomTestStringConvertible {
  /// No `clock` at all, as from a worker that does not report it.
  case noClock
  /// `ok`: a heartbeat signed before the last taken and delivered late.
  case ok
  case unconfirmed
  case quarantined
  /// `behind` or `holding` a mark lower than the last heartbeat taken: the guard did not see that time, so this
  /// clock never showed it.
  case behindALowerMark
  case holdingALowerMark

  var testDescription: String { rawValue }

  func clock(taken: Int64) -> HeartbeatClock? {
    switch self {
    case .noClock: nil
    case .ok: HeartbeatClock(state: .ok, highWater: taken)
    case .unconfirmed: HeartbeatClock(state: .unconfirmed, highWater: taken)
    case .quarantined: HeartbeatClock(state: .quarantined, highWater: taken)
    case .behindALowerMark: HeartbeatClock(state: .behind, highWater: taken - 1)
    case .holdingALowerMark: HeartbeatClock(state: .holding, highWater: taken - 1)
    }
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
    let heartbeat = try setBack.setBack(clock: unproven.clock(taken: setBack.taken))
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
  let clock = HeartbeatClock(state: .behind, highWater: setBack.taken)
  let issuedAt = harness.clock.unixSeconds - back
  for key in [try SoftwareCompositeSigningKey(), harness.fleet.key(Fleet.otherMac)] {
    let forged = try setBack.heartbeat(issuedAt: issuedAt, clock: clock, signingKey: key)
    await expectRejection(.object(.invalidSignature)) { try await harness.queue.heartbeat(forged) }
  }
  let expired = try setBack.heartbeat(
    issuedAt: harness.clock.unixSeconds - 120 - SignedObjectVerifier.clockTolerance - 1, clock: clock)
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
      by: Fleet.otherMac, issuedAt: otherTaken, clock: HeartbeatClock(state: .ok, highWater: otherTaken)))
  for _ in 0..<13 {
    try await setBack.pass()
    let heartbeat = try setBack.setBack(
      by: Fleet.otherMac, clock: HeartbeatClock(state: .behind, highWater: otherTaken))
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
    try setBack.heartbeat(issuedAt: issuedAt, clock: HeartbeatClock(state: .ok, highWater: issuedAt)))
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

/// A worker set back within its backwards limit is `holding`: it claims on, and its heartbeats are stale until its
/// clock passes the last one taken, which they show as a set-back as well as `behind` does. At the limit's highest,
/// 60 s, and liveness at its lowest, suspect after 30 s and lost after 60 s, the node is neither while it heartbeats,
/// a heartbeat late on the way included; without the credit it would be suspect, then lost.
@Test(.timeLimit(.minutes(1))) func aWorkerHoldingAtItsMarkStaysAliveAtTheLowestLiveness() async throws {
  var tuning = QueuePolicy.Tuning()
  tuning.nodeSuspectAfter = 30
  tuning.nodeLostAfter = 60
  let setBack = try await SetBack(policy: try QueuePolicy(tuning))
  let harness = setBack.harness
  let system = ManualClock(setBack.taken)
  var settings = ClockGuardSettings()
  settings.backwardsLimitSeconds = ClockGuardSettings.backwardsLimitRange.upperBound
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: try inMemoryCoordinatorDatabase()), followingSystem: system,
    settings: settings, markWriteInterval: ClockGuard.workerMarkWriteInterval)
  #expect(clockGuard.status == ClockStatus(state: .ok, highWater: setBack.taken, behindSeconds: 0))
  system.advance(by: -59)
  var credited = 0
  while system.unixSeconds + JobObjects.heartbeatInterval < setBack.taken {
    try await setBack.pass()
    system.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    let status = clockGuard.status
    #expect(status.state == .holding)
    let heartbeat = try setBack.heartbeat(
      issuedAt: system.unixSeconds, clock: HeartbeatClock(state: .holding, highWater: status.highWater))
    await expectRejection(.staleHeartbeat) { try await harness.queue.heartbeat(heartbeat) }
    credited += 1
    try await harness.queue.sweep()
    #expect(try setBack.node()?.hasSuffix(" alive") == true)
  }
  // The next heartbeat, taken, is a second later than its interval: past the lost window since the last one taken.
  harness.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval + 1))
  system.advance(by: TimeInterval(JobObjects.heartbeatInterval + 1))
  try await harness.queue.sweep()
  #expect(harness.clock.unixSeconds - setBack.taken > tuning.nodeLostAfter)
  #expect(try setBack.node()?.hasSuffix(" alive") == true)
  #expect(try setBack.attemptState() == "running")
  #expect(setBack.credits() == Double(credited))
  #expect(clockGuard.status.state == .ok)
  _ = try await harness.queue.heartbeat(
    try setBack.heartbeat(
      issuedAt: system.unixSeconds, clock: HeartbeatClock(state: .ok, highWater: system.unixSeconds)))
  #expect(try setBack.node()?.hasPrefix("\(system.unixSeconds) ") == true)
}

import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteQueue

/// The coordinator's latest clock reset, as its guard holds it, set by hand.
final class HeldLatestReset: Sendable {
  private let value = Mutex<LatestReset?>(nil)

  var current: LatestReset? { value.withLock { $0 } }

  func set(_ reset: LatestReset) { value.withLock { $0 = reset } }
}

/// A reset of the coordinator's own mark, applied at `appliedAt`, that lowered it by `lowered`: what its guard
/// says of it. Its hash stands for the reset's, which no test here signs.
func coordinatorReset(lowered: Int64, appliedAt: Int64) -> LatestReset {
  LatestReset(
    hash: Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }), lowered: lowered, appliedAt: appliedAt)
}

/// A queue on an in-memory coordinator database, with a test fleet and hand-moved clocks.
struct Harness {
  let fleet: Fleet
  let database: Database
  let roster: RosterHolder
  let sleeper = ManualSleepClock()
  let alerts = AlertLog()
  let notices = NoticeLog()
  /// The coordinator's latest clock reset, as its guard holds it; none until a test applies one.
  let latestReset = HeldLatestReset()
  let queue: JobQueue

  /// - Parameter published: whether the fleet's genesis roster is held, as if loaded; otherwise none is, as
  ///   on a coordinator before the first roster is published.
  init(
    trust: Fleet.Trust = .development, policy: QueuePolicy = QueuePolicy(), roster: RosterHolder? = nil,
    published: Bool = true, nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter,
    clockRefusals: @escaping @Sendable () -> ClockRefusals = { .neverRefused },
    clockRefusalsExclusionThreshold: Int64 = JobQueue.defaultClockRefusalsExclusionThreshold,
    nodeMetricsStaleAfter: Int64 = JobQueue.defaultNodeMetricsStaleAfter, exportsNodeReports: Bool = true,
    clockOffsetWindow: Int64 = JobQueue.defaultClockOffsetWindow,
    clockOffsetRestartFloor: Int64 = JobQueue.defaultClockOffsetRestartFloor,
    clockOffsetRestartDriftPPM: Int64 = JobQueue.defaultClockOffsetRestartDriftPPM,
    clockOffsetLimits: ClockOffsetLimitSettings = .defaults,
    clockUnmeasuredAfter: Int64 = JobQueue.defaultClockUnmeasuredAfter
  ) throws {
    fleet = try Fleet(trust: trust)
    database = try inMemoryCoordinatorDatabase()
    self.roster = roster ?? (published ? fleet.rosterHolder() : RosterHolder(fleet: fleet.fleetTrust))
    let latestReset = latestReset
    queue = JobQueue(
      database: database, roster: self.roster, clock: fleet.clock, sleeper: sleeper, metrics: .forTests(),
      policy: policy,
      alerts: alerts.record, notices: notices.record, nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter,
      clockRefusals: clockRefusals, clockRefusalsExclusionThreshold: clockRefusalsExclusionThreshold,
      nodeMetricsStaleAfter: nodeMetricsStaleAfter, exportsNodeReports: exportsNodeReports,
      clockOffsetWindow: clockOffsetWindow, clockOffsetRestartFloor: clockOffsetRestartFloor,
      clockOffsetRestartDriftPPM: clockOffsetRestartDriftPPM, clockOffsetLimits: clockOffsetLimits,
      clockUnmeasuredAfter: clockUnmeasuredAfter, latestClockReset: { latestReset.current })
  }

  var clock: ManualClock { fleet.clock }

  /// A reset of the coordinator's own mark applied now, lowering it by `lowered`, and the queue's part of its
  /// quarantine carried out: what that moved back.
  @discardableResult
  func applyReset(lowered: Int64) async throws -> [MovedAhead] {
    let reset = coordinatorReset(lowered: lowered, appliedAt: clock.unixSeconds)
    latestReset.set(reset)
    return try await queue.quarantineDatedAhead(after: reset).moved
  }

  func submit(_ spec: Data) async throws -> JobRecord {
    guard case .created(let job) = try await queue.submit(spec) else { throw HarnessError.notCreated }
    return job
  }

  func submit(
    by signer: String = Fleet.laptop, schedule: Schedule = Fleet.defaultSchedule, lifetime: Int64 = 3600
  ) async throws -> JobRecord {
    try await submit(try fleet.jobSpec(by: signer, schedule: schedule, lifetime: lifetime))
  }

  /// A heartbeat round of `node`'s worker: its heartbeat, then, while the node stands `unmeasured`, as after its
  /// first heartbeat since the queue started, the exchange that measures its clock, as the worker completes one by
  /// heartbeating again at once (docs/spec/time.md, "Limits").
  @discardableResult
  func heartbeat(
    _ node: String = Fleet.mac, capacity: Capacity = Fleet.defaultCapacity, running: [AttemptReference] = []
  ) async throws -> [AttemptReply] {
    let replies = try await queue.heartbeat(
      try fleet.heartbeat(by: node, capacity: capacity, running: running)
    )
    .attempts
    if queue.clockOffsets.standing(of: node) == .unmeasured {
      await queue.completeClockExchange(of: node, agreeingWith: clock)
    }
    return replies
  }

  func claim(_ node: String = Fleet.mac) async throws -> Offer? {
    guard case .offer(let offer) = try await queue.claim(try fleet.claim(by: node)) else { return nil }
    return offer
  }

  /// Heartbeat, then claim: the offer for `node`.
  func offer(to node: String = Fleet.mac) async throws -> Offer {
    try await heartbeat(node)
    guard let offer = try await claim(node) else { throw HarnessError.noOffer }
    return offer
  }

  @discardableResult
  func start(_ offer: Offer, by node: String = Fleet.mac) async throws -> JobRecord {
    try await queue.start(
      try fleet.start(offer.jobID, attempt: offer.attempt, by: node), jobID: offer.jobID,
      attempt: offer.attempt)
  }

  /// A job submitted, offered to `node` and started there.
  func running(
    on node: String = Fleet.mac, by submitter: String = Fleet.laptop,
    schedule: Schedule = Fleet.defaultSchedule
  ) async throws -> Offer {
    _ = try await submit(by: submitter, schedule: schedule)
    let offer = try await offer(to: node)
    try await start(offer, by: node)
    return offer
  }

  @discardableResult
  func report(_ offer: Offer, _ outcome: Outcome, by node: String = Fleet.mac) async throws -> JobRecord {
    try await queue.report(
      try fleet.result(offer.jobID, attempt: offer.attempt, outcome: outcome, by: node), jobID: offer.jobID,
      attempt: offer.attempt)
  }

  func job(_ id: String, for principal: String = Fleet.laptop) async throws -> JobRecord {
    try await queue.job(id, for: principal)
  }

  /// Moves wall time on and runs the sweep, as the coordinator's sweep service does.
  func sweep(after seconds: TimeInterval) async throws {
    clock.advance(by: seconds)
    try await queue.sweep()
  }

  func scalar(_ sql: StaticString, _ values: [SQLiteValue] = []) throws -> Int64 {
    try database.withConnection { connection in try connection.row(sql, values) { try $0.integer(0) } ?? 0 }
  }
}

/// Stores `rosters` as the chain of a database of a release before, through the roster store alone, and gives the
/// holder a queue has once it loaded them. This release's queue drops the relay admission record as it adopts a roster
/// and reads it as it loads one (queue migration 12), so it neither adopts nor loads rosters on a schema from before
/// that migration, as the release before would.
func storedInAReleaseBefore(
  _ rosters: [VerifiedRoster], in database: Database, fleet: Fleet
) throws -> RosterHolder {
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  let adoption = store.adopt(sequence: rosters.map(\.encoded), onto: nil)
  guard adoption.refusal == nil, let held = adoption.held else { throw HarnessError.notAdopted }
  return RosterHolder(
    fleet: fleet.fleetTrust, RosterHolder.Trust(roster: held.head, highestEpochSeen: held.highestEpochSeen))
}

/// The roster a release before loads from `database`, its chain verified again by the roster store, as the holder a
/// queue has once it loaded it (see ``storedInAReleaseBefore(_:in:fleet:)``).
func rosterLoadedByAReleaseBefore(from database: Database, fleet: Fleet) throws -> RosterHolder {
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  guard let held = try store.load().held else { throw HarnessError.notAdopted }
  return RosterHolder(
    fleet: fleet.fleetTrust, RosterHolder.Trust(roster: held.head, highestEpochSeen: held.highestEpochSeen))
}

enum HarnessError: Error {
  case notCreated, noOffer, notAdopted
}

/// Expects `body` to throw exactly `expected`.
func expectRejection<T>(
  _ expected: QueueRejection, sourceLocation: SourceLocation = #_sourceLocation,
  _ body: () async throws -> T
) async {
  do {
    _ = try await body()
    Issue.record("expected \(expected.reason), but it succeeded", sourceLocation: sourceLocation)
  } catch {
    #expect(error as? QueueRejection == expected, sourceLocation: sourceLocation)
  }
}

extension [AttemptReply] {
  var statuses: [AttemptStatus] { map(\.status) }
}

extension JobRecord {
  var reasons: [TransitionReason] { history.map(\.reason) }
}

/// The alerts a queue raised, in order.
final class AlertLog: Sendable {
  private let raised = Mutex<[QueueAlert]>([])

  /// Every alert but roster staleness, which a harness's first sweep raises unless a checkpoint was published, and
  /// nodes without a prekey, which its sweeps raise for every node that heartbeats and published none.
  var all: [QueueAlert] {
    everything.filter {
      switch $0 {
      case .rosterStale, .nodeWithoutPrekey: false
      default: true
      }
    }
  }

  var everything: [QueueAlert] { raised.withLock { $0 } }

  @Sendable func record(_ alert: QueueAlert) { raised.withLock { $0.append(alert) } }
}

/// The notices a queue gave, in order.
final class NoticeLog: Sendable {
  private let given = Mutex<[QueueNotice]>([])

  var all: [QueueNotice] { given.withLock { $0 } }

  @Sendable func record(_ notice: QueueNotice) { given.withLock { $0.append(notice) } }
}

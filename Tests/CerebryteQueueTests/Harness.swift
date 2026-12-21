import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteQueue

/// The time a coordinator's latest clock reset was applied, set by hand.
final class ResetFloor: Sendable {
  private let value = Mutex<Int64?>(nil)

  var current: Int64? { value.withLock { $0 } }

  func set(_ floor: Int64) { value.withLock { $0 = floor } }
}

/// A queue on an in-memory coordinator database, with a test fleet and hand-moved clocks.
struct Harness {
  let fleet: Fleet
  let database: Database
  let roster: RosterHolder
  let sleeper = ManualSleepClock()
  let alerts = AlertLog()
  let notices = NoticeLog()
  /// The time of the coordinator's latest clock reset, as its guard holds it; none until a test sets it.
  let resetFloor = ResetFloor()
  let queue: JobQueue

  /// - Parameter published: whether the fleet's genesis roster is held, as if loaded; otherwise none is, as
  ///   on a coordinator before the first roster is published.
  init(
    trust: Fleet.Trust = .development, policy: QueuePolicy = QueuePolicy(), roster: RosterHolder? = nil,
    published: Bool = true, nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter,
    clockRefusals: @escaping @Sendable () -> ClockRefusals = { .neverRefused },
    clockRefusalsExclusionThreshold: Int64 = JobQueue.defaultClockRefusalsExclusionThreshold,
    nodeMetricsStaleAfter: Int64 = JobQueue.defaultNodeMetricsStaleAfter, exportsNodeReports: Bool = true
  ) throws {
    fleet = try Fleet(trust: trust)
    database = try inMemoryCoordinatorDatabase()
    self.roster = roster ?? (published ? fleet.rosterHolder() : RosterHolder(fleet: fleet.fleetTrust))
    let resetFloor = resetFloor
    queue = JobQueue(
      database: database, roster: self.roster, clock: fleet.clock, sleeper: sleeper, metrics: .forTests(),
      policy: policy,
      alerts: alerts.record, notices: notices.record, nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfter,
      clockRefusals: clockRefusals, clockRefusalsExclusionThreshold: clockRefusalsExclusionThreshold,
      nodeMetricsStaleAfter: nodeMetricsStaleAfter, exportsNodeReports: exportsNodeReports,
      clockResetFloor: { resetFloor.current })
  }

  var clock: ManualClock { fleet.clock }

  func submit(_ spec: Data) async throws -> JobRecord {
    guard case .created(let job) = try await queue.submit(spec) else { throw HarnessError.notCreated }
    return job
  }

  func submit(
    by signer: String = Fleet.laptop, schedule: Schedule = Fleet.defaultSchedule, lifetime: Int64 = 3600
  ) async throws -> JobRecord {
    try await submit(try fleet.jobSpec(by: signer, schedule: schedule, lifetime: lifetime))
  }

  @discardableResult
  func heartbeat(
    _ node: String = Fleet.mac, capacity: Capacity = Fleet.defaultCapacity, running: [AttemptReference] = []
  ) async throws -> [AttemptReply] {
    try await queue.heartbeat(try fleet.heartbeat(by: node, capacity: capacity, running: running)).attempts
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

enum HarnessError: Error {
  case notCreated, noOffer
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

import CerebryteCoordinator
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization

/// A coordinator application over an in-memory queue and a test fleet.
struct Coordinator {
  let fleet: Fleet
  let roster: RosterHolder
  let queue: JobQueue
  /// The fleet's clock under a guard that follows it; the queue judges time by it.
  let clockGuard: ClockGuard

  /// - Parameters:
  ///   - published: whether the fleet's genesis roster is held; otherwise none is yet.
  ///   - clockAheadOfMark: how far the fleet's clock is moved past the new database's mark before the guard starts.
  ///     The backwards limit or more starts it `unconfirmed`, as a start that cannot tell a step from time passed.
  init(
    roster: RosterHolder? = nil, published: Bool = true, trust: Fleet.Trust = .development,
    sleeper: any Clock<Duration> = ManualSleepClock(), clockAheadOfMark: TimeInterval = 0,
    clockOffsetLimits: ClockOffsetLimitSettings = .defaults,
    alerts: @escaping @Sendable (QueueAlert) -> Void = { _ in },
    notices: @escaping @Sendable (QueueNotice) -> Void = { _ in }
  ) throws {
    fleet = try Fleet(trust: trust)
    self.roster = roster ?? (published ? fleet.rosterHolder() : RosterHolder(fleet: fleet.fleetTrust))
    let database = try inMemoryCoordinatorDatabase()
    fleet.clock.advance(by: clockAheadOfMark)
    clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
    let clockGuard = clockGuard
    queue = JobQueue(
      database: database, roster: self.roster, clock: clockGuard.clock, sleeper: sleeper,
      metrics: .forTests(), alerts: alerts, notices: notices, clockOffsetLimits: clockOffsetLimits,
      latestClockReset: { clockGuard.latestReset })
  }

  /// The API over the queue, gated on the guard, as the application serves it.
  func api(logger: Logger = Logger(label: "cerebryte-coordinator")) -> CoordinatorAPI {
    CoordinatorAPI(queue: queue, clockGuard: clockGuard, logger: logger)
  }

  func application(
    _ configuration: CoordinatorServer.Configuration = .init(), log: CapturedLog? = nil,
    sessionSettings: SessionSettings = SessionSettings(),
    connectionSettings: ConnectionSettings = ConnectionSettings(), descriptorLimit: Int64 = .max,
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)? = nil
  ) throws -> some ApplicationProtocol {
    let logger =
      log.map { log in Logger(label: "test") { _ in log } } ?? Logger(label: "cerebryte-coordinator")
    return try CoordinatorServer.makeApplication(
      queue: queue, clockGuard: clockGuard, alerts: alertSink(logger, metrics: queue.metrics),
      configuration: configuration, sessionSettings: sessionSettings, connectionSettings: connectionSettings,
      descriptorLimit: descriptorLimit, responderKey: responderKey, logger: logger)
  }
}

/// An alert sink that logs to `logger` and counts into `metrics`, or a registry of its own.
func alertSink(_ logger: Logger, metrics: MetricRegistry? = nil) -> AlertSink {
  let clock = SystemWallClock()
  return AlertSink(
    metrics: metrics ?? MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0), clock: clock,
    logger: logger)
}

/// The metrics and alert sink a test's session store is given: one registry, the sink logging to `logger`.
func sessionInstruments(_ logger: Logger) -> (metrics: MetricRegistry, alerts: AlertSink) {
  let metrics = MetricRegistry.forTests()
  return (metrics, alertSink(logger, metrics: metrics))
}

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(Logger.Level, String, Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(Logger.Level, String, Logger.Metadata)] { entries.withLock { $0 } }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }
}

let signedObjectMediaType = "application/vnd.cerebryte.signed-object"

extension TestClientProtocol {
  /// POSTs one signed object, exact bytes.
  func post(
    _ uri: String, _ object: Data, mediaType: String = signedObjectMediaType
  ) async throws -> TestResponse {
    try await execute(
      uri: uri, method: .post, headers: [.contentType: mediaType], body: ByteBuffer(bytes: object))
  }

  /// PUTs one signed object, exact bytes.
  func put(_ uri: String, _ object: Data) async throws -> TestResponse {
    try await execute(
      uri: uri, method: .put, headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: object))
  }
}

struct Problem: Decodable, Equatable {
  let reason: String
  let detail: String?
}

extension TestResponse {
  func json<T: Decodable>(_ type: T.Type = T.self) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(buffer: body))
  }

  var problem: Problem? { try? json() }
}

/// The subset of the Job schema the tests read.
struct JobBody: Decodable {
  let job_id: String
  let state: String
  let state_reason: String
  let submitter: String
  let attempts: [AttemptBody]
  let history: [EventBody]
  let result_object: String?

  struct AttemptBody: Decodable {
    let number: Int64
    let node_id: String
    let state: String
    let offer_expires_at: Int64
  }

  struct EventBody: Decodable {
    let to_state: String
    let reason: String
  }
}

struct AssignmentBody: Decodable {
  let job_id: String
  let attempt: Int64
  let job_spec: String
  let offer_expires_at: Int64
}

struct HeartbeatBody: Decodable {
  struct Reply: Decodable {
    let job_id: String
    let attempt: Int64
    let status: String
    let reason: String?
    let cancel_object: String?
  }

  let attempts: [Reply]
  let maximum_claim_wait_seconds: Int64
}

/// The subset of the SchedulingPolicy schema the tests read.
struct SchedulingPolicyBody: Decodable {
  struct Tuning: Decodable {
    let content_hash: String
    let signer: String
    let object: String
  }

  let roster_version: Int64
  let tuning: Tuning?
  let effective: [String: JSONValue]
}

/// A JSON number or array of numbers, as the settings in force are.
enum JSONValue: Decodable, Equatable {
  case number(Int64)
  case numbers([Int64])

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let number = try? container.decode(Int64.self) {
      self = .number(number)
    } else {
      self = .numbers(try container.decode([Int64].self))
    }
  }
}

import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

/// A coordinator application over an in-memory queue and a test fleet.
struct Coordinator {
  let fleet: Fleet
  let roster: RosterHolder
  let queue: JobQueue
  /// The queue's database, for a test that makes it fail.
  let database: Database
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
    database = try inMemoryCoordinatorDatabase()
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

  /// The application, bounded by `limits` when given, a test holding them; otherwise by limits made of
  /// `rateLimitSettings`, as `makeApplication` makes them. `onServerRunning` is given the listening socket; the
  /// per-peer limit leaves out the peers `exemptingPeers` holds.
  func application(
    _ configuration: CoordinatorServer.Configuration = .init(), log: CapturedLog? = nil,
    sessionSettings: SessionSettings = SessionSettings(),
    connectionSettings: ConnectionSettings = ConnectionSettings(),
    rateLimitSettings: RateLimitSettings = RateLimitSettings(), linkSettings: LinkSettings = LinkSettings(),
    limits: SignedRequestLimits? = nil,
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)? = nil,
    onServerRunning: @escaping @Sendable (any Channel) async -> Void = { _ in },
    exemptingPeers: @escaping @Sendable (SocketAddress) -> Bool = PeerConnectionLimit.isLoopback,
    sessionInterleaving: SessionService.Interleaving = SessionService.Interleaving()
  ) throws -> some ApplicationProtocol {
    let logger =
      log.map { log in Logger(label: "test") { _ in log } } ?? Logger(label: "cerebryte-coordinator")
    let alerts = alertSink(logger, metrics: queue.metrics)
    try rateLimitSettings.validate()
    return try CoordinatorServer.makeApplication(
      queue: queue, clockGuard: clockGuard, alerts: alerts, configuration: configuration,
      sessionSettings: sessionSettings, connectionSettings: connectionSettings,
      rateLimitSettings: rateLimitSettings, linkSettings: linkSettings,
      limits: limits ?? self.limits(rateLimitSettings, logger: logger, alerts: alerts),
      responderKey: responderKey, scrape: nil,
      clockResetRefusalLogWindow: CoordinatorServer.defaultClockResetRefusalLogWindow,
      listenerAddressCheckInterval: CoordinatorServer.defaultListenerAddressCheckInterval, logger: logger,
      services: [], onServerRunning: onServerRunning, onScrapeListening: { _ in },
      exemptingPeers: exemptingPeers, sessionInterleaving: sessionInterleaving)
  }

  /// Limits made of `settings` as `makeApplication` makes them, over the queue's metrics and the guard's monotonic
  /// time.
  func limits(
    _ settings: RateLimitSettings = RateLimitSettings(), logger: Logger = Logger(label: "test"),
    alerts: AlertSink? = nil
  ) -> SignedRequestLimits {
    let clockGuard = clockGuard
    return SignedRequestLimits(
      settings: settings, elapsed: { clockGuard.elapsed }, metrics: queue.metrics,
      alerts: alerts ?? alertSink(logger, metrics: queue.metrics), logger: logger)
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

/// What a test logger was given. One is shared by every copy of its logger, which a server's connections set metadata
/// on at once, so the metadata is behind a lock.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(Logger.Level, String, Logger.Metadata)]>([])
  private let entrySources = Mutex<[String]>([])
  private let heldMetadata = Mutex<Logger.Metadata>([:])
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(Logger.Level, String, Logger.Metadata)] { entries.withLock { $0 } }
  /// The source of each line, in the order of ``all``: the module swift-log names in it.
  var sources: [String] { entrySources.withLock { $0 } }

  var metadata: Logger.Metadata {
    get { heldMetadata.withLock { $0 } }
    set { heldMetadata.withLock { $0 = newValue } }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { heldMetadata.withLock { $0[key] } }
    set { heldMetadata.withLock { $0[key] = newValue } }
  }

  func log(event: LogEvent) {
    entries.withLock {
      $0.append((event.level, event.message.description, event.metadata ?? [:]))
      entrySources.withLock { $0.append(event.source) }
    }
  }
}

let signedObjectMediaType = "application/vnd.cerebryte.signed-object"

/// Runs `body` as a request inside a session the direct listener took runs: with `peer`, the session's peer, as the
/// request's principal, and the direct listener as its origin, as ``SessionDispatcher`` sets them around the
/// operation's own handler. A signed request is checked on its own signature, whoever the peer is. A request the
/// router's test framework answers in `body` carries them, since that framework answers in a child task of the
/// caller's; a live server's does not. The frames themselves, and relayed sessions, are tested in SessionAPITests,
/// SessionDispatchTests and SessionOriginTests.
func inSession<T>(of peer: String = Fleet.laptop, _ body: () async throws -> T) async rethrows -> T {
  try await RequestOrigin.$current.withValue(.direct) {
    try await RequestPrincipal.$current.withValue(peer) { try await body() }
  }
}

extension ApplicationProtocol {
  /// Tests the application through its router, as `test(.router, _:)` does, each request answered as inside a session
  /// of `peer` (``inSession(of:_:)``).
  func testInSession<Value>(
    of peer: String = Fleet.laptop, _ test: @Sendable (any TestClientProtocol) async throws -> Value
  ) async throws -> Value {
    try await inSession(of: peer) { try await self.test(.router, test) }
  }
}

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

// MARK: - Listeners

/// A connection to the listener on `port` that has had one request answered: the listener holds it.
func heldConnection(to port: Int) async throws -> TestClient {
  let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
  client.connect()
  #expect(try await client.get("/health").status == .ok)
  return client
}

/// A request on a connection of its own, and whether it has been answered.
final class WaitingRequest: Sendable {
  let client: TestClient
  private let isAnswered = Mutex(false)
  private let answer = Mutex<Task<HTTPResponse.Status, any Error>?>(nil)

  init(to port: Int) {
    client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    let task = Task { [self] in
      let status = try await client.get("/health").status
      isAnswered.withLock { $0 = true }
      return status
    }
    answer.withLock { $0 = task }
  }

  var answered: Bool { isAnswered.withLock { $0 } }

  /// The status of the answer, waited for no longer than the tests' bound.
  func status() async throws -> HTTPResponse.Status {
    let task = try #require(answer.withLock { $0 })
    return try await value(of: task)
  }
}

/// Runs `application` as `serve` runs it, and `body` with the port it listens on once it does. Not in
/// HummingbirdTesting's live mode, which binds an address of its own with a configuration that has no connection
/// limit.
func serving(
  _ application: some ApplicationProtocol, listening port: borrowing Mutex<Int?>,
  _ body: (_ port: Int) async throws -> Void
) async throws {
  let running = Task { try await application.run() }
  do {
    try await eventually { port.withLock { $0 } != nil }
    try await body(try #require(port.withLock { $0 }))
  } catch {
    running.cancel()
    _ = try? await value(of: running)
    throw error
  }
  running.cancel()
  try await value(of: running)
}

import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteStorage
import Hummingbird
import Logging
import OpenAPIHummingbird
import OpenAPIRuntime
import ServiceLifecycle
import Synchronization

/// Builds the coordinator's HTTP application.
public enum CoordinatorServer {
  /// Loopback by default: the API is reached through enrolled, encrypted sessions,
  /// never by exposing the coordinator directly.
  public static let defaultHost = "127.0.0.1"
  /// 23732 spells CEREB on a phone keypad.
  public static let defaultPort = 23732

  /// A host the coordinator will not listen on: it listens on loopback only until it has a direct listener.
  public struct NonLoopbackHost: Error, Equatable, CustomStringConvertible {
    public let host: String

    public init(host: String) { self.host = host }

    public var description: String {
      "--host is \(host); the coordinator listens on a loopback address only, such as 127.0.0.1 or ::1"
    }
  }

  /// Whether `host` is a loopback address written literally (``LoopbackAddress/isLiteral(_:)``).
  public static func isLoopback(_ host: String) -> Bool { LoopbackAddress.isLiteral(host) }

  public struct Configuration: Sendable {
    public var host: String
    public var port: Int

    public init(host: String = CoordinatorServer.defaultHost, port: Int = CoordinatorServer.defaultPort) {
      self.host = host
      self.port = port
    }
  }

  /// The long-poll claim's path, from the API description.
  private static let claimPath = "/attempts/claim"
  /// The frames' path, from the API description: a frame may carry a claim.
  private static let framesPath = "/sessions/frames"

  /// The coordinator's HTTP application over `queue`, running `services` beside the server and the queue's sweep.
  /// `onServerRunning` is called with its port once the server has bound its address and listens; a run that cannot
  /// bind it throws instead.
  ///
  /// - Parameters:
  ///   - clockGuard: the guard whose guarded time the queue was made with: sessions judge time by it too, and the
  ///     sweep writes its mark.
  ///   - sessionSettings: refused when one is outside its range; each one not at its default is logged as
  ///     `coordinator_setting_changed`.
  ///   - connectionSettings: the API listener's connection limit, idle bound and request read deadline, and the
  ///     descriptors held back, refused and logged as the session settings are. `serve` checks them against the
  ///     process's descriptors before it opens anything (``ConnectionSettings/checkDescriptors(scrape:limit:)``).
  ///   - rateLimitSettings: each identity's request and handshake budgets, refused and logged as the session
  ///     settings are.
  ///   - requireSessions: whether the operations a session may carry are refused outside one, but for those answered
  ///     outside a session whatever the setting; logged as `coordinator_setting_changed` when on.
  ///   - alerts: where the sessions' alerts go: the sink the queue's go to as well.
  ///   - responderKey: loads the coordinator's key, to answer sessions as its pinned identity once it is enrolled;
  ///     with none, the session operations answer `session_unavailable`.
  ///   - scrape: the scrape listener, run as a service of its own over the queue's metrics and the nodes' reports
  ///     it exports, never on this application's listener; none unless given. Each of its settings not at its default is logged as
  ///     `coordinator_setting_changed`. `onScrapeListening` is called with its port once it listens.
  public static func makeApplication(
    queue: JobQueue, clockGuard: ClockGuard, alerts: AlertSink,
    configuration: Configuration = Configuration(),
    sessionSettings: SessionSettings = SessionSettings(),
    connectionSettings: ConnectionSettings = ConnectionSettings(),
    rateLimitSettings: RateLimitSettings = RateLimitSettings(), requireSessions: Bool = false,
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)? = nil,
    scrape: ScrapeListener.Configuration? = nil,
    clockResetRefusalLogWindow: Int64 = CoordinatorServer.defaultClockResetRefusalLogWindow,
    logger: Logger = Logger(label: "cerebryte-coordinator"),
    services: [any Service] = [], onServerRunning: @escaping @Sendable (Int?) async -> Void = { _ in },
    onScrapeListening: @escaping @Sendable (Int?) async -> Void = { _ in }
  ) throws -> some ApplicationProtocol {
    // Checked before the limits are made of them, as the rest are by the application.
    try rateLimitSettings.validate()
    return try makeApplication(
      queue: queue, clockGuard: clockGuard, alerts: alerts, configuration: configuration,
      sessionSettings: sessionSettings, connectionSettings: connectionSettings,
      rateLimitSettings: rateLimitSettings,
      limits: SignedRequestLimits(
        settings: rateLimitSettings, elapsed: { clockGuard.elapsed }, metrics: queue.metrics, alerts: alerts,
        logger: logger),
      requireSessions: requireSessions, responderKey: responderKey, scrape: scrape,
      clockResetRefusalLogWindow: clockResetRefusalLogWindow,
      logger: logger, services: services, onServerRunning: onServerRunning,
      onScrapeListening: onScrapeListening)
  }

  /// The application as the public `makeApplication` makes it, bounded by `limits`, which are made of
  /// `rateLimitSettings`: a test holds them, to take a verification itself.
  static func makeApplication(
    queue: JobQueue, clockGuard: ClockGuard, alerts: AlertSink, configuration: Configuration,
    sessionSettings: SessionSettings, connectionSettings: ConnectionSettings,
    rateLimitSettings: RateLimitSettings,
    limits: SignedRequestLimits, requireSessions: Bool = false,
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)?,
    scrape: ScrapeListener.Configuration?, clockResetRefusalLogWindow: Int64, logger: Logger,
    services: [any Service], onServerRunning: @escaping @Sendable (Int?) async -> Void,
    onScrapeListening: @escaping @Sendable (Int?) async -> Void
  ) throws -> some ApplicationProtocol {
    guard isLoopback(configuration.host) else { throw NonLoopbackHost(host: configuration.host) }
    try sessionSettings.validate()
    try connectionSettings.validate()
    try rateLimitSettings.validate()
    warnOfChangedSettings(sessionSettings.values, logger: logger)
    warnOfChangedSettings(connectionSettings.values, logger: logger)
    warnOfChangedSettings(rateLimitSettings.values, logger: logger)
    warnOfChangedSettings([("require_sessions", requireSessions ? "on" : "off", "off")], logger: logger)
    warnOfChangedSettings(
      [
        (
          "clock_reset_refusal_log_window_seconds", clockResetRefusalLogWindow,
          CoordinatorServer.defaultClockResetRefusalLogWindow
        )
      ], logger: logger)
    var listener: (any Service)?
    if let scrape {
      listener = try ScrapeListener.makeApplication(
        configuration: scrape, metrics: queue.metrics, snapshot: { queue.scrapeSnapshot(collectedAt: $0) },
        clock: clockGuard.rawClock, logger: logger, onServerRunning: onScrapeListening)
      warnOfChangedSettings(scrape.settings.values, logger: logger)
    }
    let handlers = RecordedHandlers()
    let clock = clockGuard.clock
    let store = SessionStore(
      settings: sessionSettings, clock: clock, signingClock: clockGuard.rawClock,
      roster: { queue.heldRoster }, replayStore: queue.replayStore,
      metrics: queue.metrics, alerts: alerts, logger: logger,
      rateLimits: limits.rateLimits, verifications: limits.verifications)
    let sessions = SessionService(
      store: store,
      responder: ResponderIdentity(
        queue: queue, loadKey: responderKey, clock: clock, logger: logger,
        failureLogWindow: sessionSettings.refusalAlertWindowSeconds),
      handlers: handlers,
      logger: logger)
    let router = Router()
    router.add(middleware: WithdrawOnDisconnectMiddleware(path: claimPath))
    router.add(middleware: FrameConnectionMiddleware(path: framesPath))
    // Requests the generated code cannot decode (wrong media type, missing or malformed parameters) get
    // their 4xx status instead of a 500. Each handler is also recorded, for a session's requests.
    let coordinatorClock = CoordinatorClock(
      clockGuard: clockGuard, alerts: alerts, metrics: queue.metrics, logger: logger,
      resetRefusalLogWindow: clockResetRefusalLogWindow,
      resetAgreementMilliseconds: queue.clockOffsetLimits.refuseMilliseconds)
    try CoordinatorAPI(
      queue: queue, clock: coordinatorClock, sessions: sessions, limits: limits,
      requiresSessions: requireSessions, logger: logger
    )
    .registerHandlers(
      on: RecordingTransport(transport: router, recorded: handlers),
      middlewares: [ErrorHandlingMiddleware()])
    // The start's clock event and a mark with the boot clock beside it are written at once.
    coordinatorClock.checkpoint()
    var running: [any Service] = [
      SweepService(
        queue: queue, sessions: store, clock: coordinatorClock, sleeper: ContinuousClock(), logger: logger),
      SessionShutdown(sessions: sessions),
    ]
    if let listener { running.append(listener) }
    running.append(contentsOf: services)
    let readDeadlineClosings = RequestReadDeadline.Closings(
      listener: .api, seconds: connectionSettings.requestReadSeconds, metrics: queue.metrics,
      clock: clockGuard.rawClock, logger: logger)
    return Application(
      router: router,
      server: .http1(
        configuration: .init(
          additionalChannelHandlers: [RequestReadDeadline(closings: readDeadlineClosings)],
          idleTimeout: .seconds(connectionSettings.idleSeconds)),
        closingUnserved: UnservedConnections(
          listener: .api, metrics: queue.metrics, clock: clockGuard.rawClock, logger: logger)),
      configuration: .init(
        address: .hostname(configuration.host, port: configuration.port), serverName: "cerebryte-coordinator",
        availableConnectionsDelegate: ConnectionLimit(
          listener: .api, maximum: connectionSettings.maximum, metrics: queue.metrics,
          clock: clockGuard.rawClock,
          logger: logger)),
      services: running,
      onServerRunning: { channel in await onServerRunning(channel.localAddress?.port) },
      logger: logger
    )
  }
}

/// Ends every session as the coordinator stops, logging each: none survives a restart. It is what holds the session
/// service, for as long as the application runs.
struct SessionShutdown: Service {
  let sessions: SessionService

  func run() async {
    try? await gracefulShutdown()
    sessions.store.closeAll(.shutdown)
  }
}

/// The server does not cancel a handler when its client disconnects. For the long-poll `path`, this cancels the
/// handler as soon as the connection's inbound side closes, so a claim that can no longer be answered is
/// withdrawn instead of being offered a job. `path` is compared with the route the router matched, never the
/// request's own path, so every spelling the router takes for it is watched.
struct WithdrawOnDisconnectMiddleware<Context: RequestContext>: RouterMiddleware {
  let path: String

  func handle(
    _ request: Request, context: Context, next: (Request, Context) async throws -> Response
  ) async throws -> Response {
    guard context.endpointPath == path else { return try await next(request, context) }
    var response: Response
    do {
      response = try await request.body.consumeWithCancellationOnInboundClose { body in
        var request = request
        request.body = body
        return try await next(request, context)
      }
    } catch is CancellationError {
      // The peer has gone: nothing reads this answer, and the server need not log the cancellation as a failure.
      response = Response(status: .noContent)
    }
    // Watching the connection read it on past the request, so the server closes it once this is answered.
    response.headers[.connection] = "close"
    return response
  }
}

/// For the frames' `path`, holds the connection a frame came on for as long as its request is answered, so a claim the
/// frame carries is withdrawn once the connection's inbound side closes, as a claim outside a session is
/// (``FrameConnection``). `path` is compared with the route the router matched, as for the long-poll's.
struct FrameConnectionMiddleware<Context: RequestContext>: RouterMiddleware {
  let path: String

  func handle(
    _ request: Request, context: Context, next: (Request, Context) async throws -> Response
  ) async throws -> Response {
    guard context.endpointPath == path else { return try await next(request, context) }
    let connection = FrameConnection(body: request.body)
    var response = try await FrameConnection.$current.withValue(connection) {
      try await next(request, context)
    }
    // A claim's watch read the connection on past the request, so the server closes it once this is answered.
    if connection.watched { response.headers[.connection] = "close" }
    return response
  }
}

/// The connection a session's frame came on. A claim the frame carries watches it, and is canceled once its inbound
/// side closes. Nothing else does: watching reads the connection on past its request, so the server closes the
/// connection once the request is answered, as it closes a claim's outside a session.
///
/// Watching needs the body of a request the server read from a connection: on a body made from a buffer, as a relay
/// or a carrier inside the process would hand over, the server's watch traps. Such a carrier must bring its own
/// signal of the peer gone, and set no ``current``.
final class FrameConnection: Sendable {
  private let body: RequestBody
  private let watching = Mutex(false)

  init(body: RequestBody) { self.body = body }

  /// Set by ``FrameConnectionMiddleware`` while a frame's request is answered; nil anywhere else.
  @TaskLocal static var current: FrameConnection?

  /// Whether a request watched the connection, which the server then closes.
  var watched: Bool { watching.withLock { $0 } }

  /// Runs `operation`; canceled, and `CancellationError` thrown, once the connection's inbound side closes.
  func cancelingOnClose<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
    watching.withLock { $0 = true }
    return try await body.withCancellationOnInboundClose(operation)
  }
}

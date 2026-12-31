import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteSessionServer
import CerebryteStorage
import Hummingbird
import Logging
import NIOCore
import OpenAPIHummingbird
import OpenAPIRuntime
import ServiceLifecycle
import Synchronization

/// Builds the coordinator's HTTP application.
public enum CoordinatorServer {
  /// Loopback by default: listening beyond this Mac is the operator's choice of one address (``ListenerHost``).
  public static let defaultHost = "127.0.0.1"
  /// 23732 spells CEREB on a phone keypad.
  public static let defaultPort = 23732

  public struct Configuration: Sendable {
    public var host: String
    public var port: Int

    public init(host: String = CoordinatorServer.defaultHost, port: Int = CoordinatorServer.defaultPort) {
      self.host = host
      self.port = port
    }
  }

  /// The frames' path, from the API description: a frame may carry a claim, which travels in a session only.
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
  ///   - connectionSettings: the API listener's connection limits, idle bound, bounds on delivering answers and
  ///     request read deadline, and the descriptors held back, refused and logged as the session settings are.
  ///     `serve` checks them against the process's descriptors, and the cap on how long answers may wait against
  ///     the rate, before it opens anything (``ConnectionSettings/checkDescriptors(scrape:in:)``,
  ///     ``ConnectionSettings/checkWaitCap()``).
  ///   - rateLimitSettings: each identity's request and handshake budgets, refused and logged as the session
  ///     settings are.
  ///   - linkSettings: the limits on the gateway links and the routed sessions they carry, refused and logged as the
  ///     session settings are.
  ///   - alerts: where the sessions' alerts go: the sink the queue's go to as well.
  ///   - responderKey: loads the coordinator's key, to answer sessions as its pinned identity once it is enrolled;
  ///     with none, the session operations answer `session_unavailable`.
  ///   - scrape: the scrape listener, run as a service of its own over the queue's metrics and the nodes' reports
  ///     it exports, never on this application's listener; none unless given. Each of its settings not at its default is logged as
  ///     `coordinator_setting_changed`. `onScrapeListening` is called with its port once it listens.
  ///   - listenerAddressCheckInterval: seconds between two checks that each listener's address is still held
  ///     (``ListenerAddressService``), logged as the session settings are.
  public static func makeApplication(
    queue: JobQueue, clockGuard: ClockGuard, alerts: AlertSink,
    configuration: Configuration = Configuration(),
    sessionSettings: SessionSettings = SessionSettings(),
    connectionSettings: ConnectionSettings = ConnectionSettings(),
    rateLimitSettings: RateLimitSettings = RateLimitSettings(),
    linkSettings: LinkSettings = LinkSettings(),
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)? = nil,
    scrape: ScrapeListener.Configuration? = nil,
    clockResetRefusalLogWindow: Int64 = CoordinatorServer.defaultClockResetRefusalLogWindow,
    listenerAddressCheckInterval: Int64 = CoordinatorServer.defaultListenerAddressCheckInterval,
    logger: Logger = Logger(label: "cerebryte-coordinator"),
    services: [any Service] = [], onServerRunning: @escaping @Sendable (Int?) async -> Void = { _ in },
    onScrapeListening: @escaping @Sendable (Int?) async -> Void = { _ in }
  ) throws -> some ApplicationProtocol {
    // Checked before the limits are made of them, as the rest are by the application.
    try rateLimitSettings.validate()
    return try makeApplication(
      queue: queue, clockGuard: clockGuard, alerts: alerts, configuration: configuration,
      sessionSettings: sessionSettings, connectionSettings: connectionSettings,
      rateLimitSettings: rateLimitSettings, linkSettings: linkSettings,
      limits: SignedRequestLimits(
        settings: rateLimitSettings, elapsed: { clockGuard.elapsed }, metrics: queue.metrics, alerts: alerts,
        logger: logger),
      responderKey: responderKey, scrape: scrape,
      clockResetRefusalLogWindow: clockResetRefusalLogWindow,
      listenerAddressCheckInterval: listenerAddressCheckInterval,
      logger: logger, services: services, onServerRunning: { await onServerRunning($0.localAddress?.port) },
      onScrapeListening: onScrapeListening, exemptingPeers: PeerConnectionLimit.isLoopback)
  }

  /// The application as the public `makeApplication` makes it, bounded by `limits`, which are made of
  /// `rateLimitSettings`: a test holds them, to take a verification itself. `onServerRunning` is called with the
  /// listening socket once it listens and is watched for accept errors (``AcceptErrors``): the public one passes on
  /// its port, and a test reaches the socket through it. The per-peer limit leaves out the peers `exemptingPeers`
  /// holds: loopback ones, as the public one passes, unless a test limits them, as its connections come from loopback.
  static func makeApplication(
    queue: JobQueue, clockGuard: ClockGuard, alerts: AlertSink, configuration: Configuration,
    sessionSettings: SessionSettings, connectionSettings: ConnectionSettings,
    rateLimitSettings: RateLimitSettings, linkSettings: LinkSettings,
    limits: SignedRequestLimits,
    responderKey: (@Sendable (CoordinatorIdentity) throws -> any CompositeSigningKey)?,
    scrape: ScrapeListener.Configuration?, clockResetRefusalLogWindow: Int64,
    listenerAddressCheckInterval: Int64, logger: Logger,
    services: [any Service], onServerRunning: @escaping @Sendable (any Channel) async -> Void,
    onScrapeListening: @escaping @Sendable (Int?) async -> Void,
    exemptingPeers: @escaping @Sendable (SocketAddress) -> Bool,
    sessionInterleaving: SessionService.Interleaving = SessionService.Interleaving()
  ) throws -> some ApplicationProtocol {
    let listenerHost = try ListenerHost(configuration.host)
    try sessionSettings.validate()
    try connectionSettings.validate()
    try rateLimitSettings.validate()
    try linkSettings.validate()
    warnOfChangedSettings(sessionSettings.values, logger: logger)
    warnOfChangedSettings(connectionSettings.values, logger: logger)
    warnOfChangedSettings(rateLimitSettings.values, logger: logger)
    warnOfChangedSettings(linkSettings.values, logger: logger)
    warnOfChangedSettings(
      [
        (
          "clock_reset_refusal_log_window_seconds", clockResetRefusalLogWindow,
          CoordinatorServer.defaultClockResetRefusalLogWindow
        ),
        (
          "listener_address_check_interval_seconds", listenerAddressCheckInterval,
          CoordinatorServer.defaultListenerAddressCheckInterval
        ),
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
    let links = GatewayLinks(
      clock: clock, roster: { queue.heldRoster }, metrics: queue.metrics, logger: logger)
    let waiters = RoutedWaiters()
    let store = SessionStore(
      settings: sessionSettings, clock: clock, signingClock: clockGuard.rawClock,
      roster: { queue.heldRoster }, replayStore: queue.replayStore,
      metrics: queue.metrics, alerts: alerts, logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
      linkSettings: linkSettings,
      rateLimits: limits.rateLimits, verifications: limits.verifications, elapsed: { clockGuard.elapsed },
      routedEnded: { ends in
        links.tell(ends)
        waiters.ended(ends)
      }, holdsLink: { links.forwarding(to: $0) != nil })
    let sessions = SessionService(
      store: store,
      responder: ResponderIdentity(
        queue: queue, loadKey: responderKey, clock: clock, logger: logger,
        failureLogWindow: sessionSettings.refusalAlertWindowSeconds),
      handlers: handlers, links: links, waiters: waiters, interleaving: sessionInterleaving,
      logger: logger)
    let signIns = GatewaySignIns(
      links: links, clockGuard: clockGuard, roster: { queue.heldRoster }, replayStore: queue.replayStore,
      verifications: limits.verifications, metrics: queue.metrics, logger: logger)
    let linkEnvironment = LinkEnvironment(
      settings: linkSettings,
      instruments: LinkInstruments(metrics: queue.metrics, clock: clockGuard.rawClock, logger: logger),
      signIn: { signIns.signIn($0, on: $1) }, closed: links.release, servingLapsed: sessions.recheckLinks,
      ended: sessions.responderEnded)
    let router = Router()
    // First, so every request this listener takes, and every session its hellos open, is the direct listener's.
    router.add(middleware: DirectListenerMiddleware())
    router.add(middleware: FrameConnectionMiddleware(path: framesPath))
    // Requests the generated code cannot decode (wrong media type, missing or malformed parameters) get
    // their 4xx status instead of a 500. Each handler is also recorded, for a session's requests.
    let coordinatorClock = CoordinatorClock(
      clockGuard: clockGuard, alerts: alerts, metrics: queue.metrics, logger: logger,
      resetRefusalLogWindow: clockResetRefusalLogWindow,
      resetAgreementMilliseconds: queue.clockOffsetLimits.refuseMilliseconds)
    try CoordinatorAPI(
      queue: queue, clock: coordinatorClock, sessions: sessions, limits: limits, logger: logger
    )
    .registerHandlers(
      on: RecordingTransport(transport: router, recorded: handlers),
      middlewares: [ErrorHandlingMiddleware()])
    // The start's clock event and a mark with the boot clock beside it are written at once.
    coordinatorClock.checkpoint()
    var running: [any Service] = [
      SweepService(
        queue: queue, sessions: store, clock: coordinatorClock, sleeper: ContinuousClock(), logger: logger,
        links: links),
      SessionShutdown(sessions: sessions),
      ListenerAddressService(
        listeners: [.init(label: .api, address: configuration.host)]
          + (scrape.map { [.init(label: .scrape, address: $0.address.host)] } ?? []),
        intervalSeconds: listenerAddressCheckInterval, sleeper: ContinuousClock(), metrics: queue.metrics,
        alerts: alerts, logger: logger),
    ]
    if let listener { running.append(listener) }
    running.append(contentsOf: services)
    let readDeadlineClosings = RequestReadDeadline.Closings(
      listener: .api, seconds: connectionSettings.requestReadSeconds, metrics: queue.metrics,
      clock: clockGuard.rawClock, logger: logger)
    let idleClosings = ConnectionIdleBound.Closings(
      listener: .api, seconds: connectionSettings.idleSeconds, metrics: queue.metrics,
      clock: clockGuard.rawClock, logger: logger)
    let acceptErrors = AcceptErrors(
      listener: .api, metrics: queue.metrics, clock: clockGuard.rawClock, logger: logger)
    return Application(
      router: router,
      server: .serving(
        {
          GatewayLinkChannel(
            responder: $0, readDeadline: readDeadlineClosings, idle: idleClosings, link: linkEnvironment)
        },
        closingUnserved: UnservedConnections(
          listener: .api, metrics: queue.metrics, clock: clockGuard.rawClock, logger: logger),
        closingStalled: connectionSettings.writeStalls(
          metrics: queue.metrics, clock: clockGuard.rawClock, logger: logger),
        cappingPeers: PeerConnectionLimit(
          listener: .api, maximum: connectionSettings.perPeerMaximum, metrics: queue.metrics,
          clock: clockGuard.rawClock, logger: logger, exempting: exemptingPeers)),
      configuration: .init(
        address: .hostname(configuration.host, port: configuration.port), serverName: "cerebryte-coordinator",
        availableConnectionsDelegate: ConnectionLimit(
          listener: .api, maximum: connectionSettings.maximum, metrics: queue.metrics,
          clock: clockGuard.rawClock,
          logger: logger)),
      services: running,
      onServerRunning: { socket in
        // Its scope, never its address: whether the listener reaches beyond this Mac is what an operator checks.
        logger.info(
          "listener_started",
          metadata: ["listener": "\(ListenerLabel.api.rawValue)", "scope": "\(listenerHost.scope.rawValue)"])
        await acceptErrors.watch(socket)
        await onServerRunning(socket)
      },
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

/// Answers each request the coordinator's own listener takes as one from the direct listener (``RequestOrigin``): the
/// one place that origin is given to a request over HTTP. A request nothing gave an origin is answered as a relay's.
struct DirectListenerMiddleware<Context: RequestContext>: RouterMiddleware {
  func handle(
    _ request: Request, context: Context, next: (Request, Context) async throws -> Response
  ) async throws -> Response {
    try await RequestOrigin.$current.withValue(.direct) { try await next(request, context) }
  }
}

/// For the frames' `path`, holds the connection a frame came on for as long as its request is answered, so a claim the
/// frame carries is withdrawn once the connection's inbound side closes, rather than offered a job nothing can answer
/// (``FrameConnection``). The server does not cancel a handler when its client disconnects. `path` is compared with
/// the route the router matched, never the request's own path, so every spelling the router takes for it is watched.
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
/// connection once the request is answered.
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

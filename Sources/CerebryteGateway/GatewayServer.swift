import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteScrape
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging

/// A model gateway at work (docs/spec/gateway.md), under development trust only: it enrolls as a node when it has
/// not, opens its state, keeps its roster current through its own session with the coordinator, sweeps its session
/// table and its model requests and writes its clock mark on an interval, and dials its link to the coordinator, which
/// carries its routed sessions (``LinkDialer``), until it is canceled.
public enum GatewayServer {
  /// How often the session table is swept, the standing judged again and the clock's mark written when due.
  static let sweepInterval: Duration = .seconds(5)
  /// How far the gateway's clock may be from the coordinator's as it enrolls: a worker's refuse limit.
  static let clockOffsetRefuseMilliseconds: Int64 = 5_000

  /// The transport the gateway sends to the provider through: URLSession, each request bounded in time by
  /// `settings` (``URLSessionUpstreamTransport/configuration(_:)``).
  static func upstreamTransport(_ settings: GatewaySettings) -> URLSessionUpstreamTransport {
    URLSessionUpstreamTransport(configuration: URLSessionUpstreamTransport.configuration(settings))
  }

  /// Descriptors the gateway holds back beside those open at its start and its scrape listener's socket and
  /// connections, as a worker does: fixed, not a setting (docs/operations.md, "Connection limits").
  static let descriptorsReserved: Int64 = 64

  /// Refuses a scrape listener with `settings` when its socket, its connection limit with its burst, and the
  /// ``descriptorsReserved``, together with the descriptors `usage` has open, could need more than its limit. Checked
  /// before anything in the state directory is made or opened, so a refused start changes nothing there.
  public static func checkDescriptors(
    scrape settings: ScrapeSettings, in usage: DescriptorBudget.Usage
  ) throws(DescriptorBudget.Exceeded) {
    try DescriptorBudget.check(
      [settings.connectionLimit], reserved: descriptorsReserved, reserveSetting: nil, in: usage)
  }

  /// A scrape listener the gateway runs: where it listens and its settings. Its token is the one in the state
  /// directory, made the first time.
  public struct Scrape: Sendable {
    public let address: ScrapeAddress
    public let settings: ScrapeSettings

    public init(address: ScrapeAddress, settings: ScrapeSettings) {
      self.address = address
      self.settings = settings
    }
  }

  /// Runs the gateway in `stateDirectory` against the coordinator at `coordinator` until the task is canceled, with
  /// the credential sealed in the state directory, and with `scrape`, its scrape listener.
  public static func run(
    stateDirectory: String, coordinator: CoordinatorAddress, routes: ModelRoutes, settings: GatewaySettings,
    clocks: NodeClocks, scrape: Scrape?, logger: Logger
  ) async throws(GatewayStartupError) {
    try await run(
      stateDirectory: stateDirectory, carrier: APICarrier(address: coordinator, logger: logger),
      serverURL: coordinator.url, routes: routes, settings: settings,
      credentials: SealedCredentialSource(stateDirectory: stateDirectory), clocks: clocks, logger: logger,
      sleeper: ContinuousClock(), scrape: scrape, link: LinkTarget(coordinator))
  }

  /// - Parameters:
  ///   - carrier: what reaches the coordinator: the enrollment, the directory outside a session, and the gateway's
  ///     session with it.
  ///   - credentials: where the credential the gateway sends to the provider comes from, read once the gateway is
  ///     enrolled and its state loaded; a start without one is refused.
  ///   - hardening: done first, before anything is read: ``GatewayStartup/harden(environment:)`` but in tests.
  ///   - scrape: the scrape listener, run beside the gateway over its metrics. Its token is loaded, or made, once
  ///     the database is open, after the hardening, the settings and the trust are checked, so a start they refuse
  ///     makes none. It binds then, before the gateway enrolls or sends anything, and a token that cannot be read
  ///     or made, or a listener that fails, such as one that cannot bind its address, stops the gateway as
  ///     `metrics_listener_failed`. Its settings not at their defaults are logged as `gateway_setting_changed`.
  ///     `onScrapeListening` is called with its port once it listens.
  ///   - serving: handed the gateway once it serves.
  ///   - link: where the gateway dials its link once it serves; none is dialed without one.
  static func run(
    stateDirectory: String, carrier: any SessionCarrier & EnrollmentTransport, serverURL: URL,
    routes: ModelRoutes, settings: GatewaySettings, credentials: any CredentialSource, clocks: NodeClocks,
    logger: Logger,
    sleeper: any Clock<Duration>,
    hardening: () throws(GatewayStartupError) -> Void = { () throws(GatewayStartupError) in
      try GatewayStartup.harden()
    },
    scrape: Scrape? = nil,
    onScrapeListening: @escaping @Sendable (Int?) async -> Void = { _ in },
    serving: (@Sendable (Gateway) -> Void)? = nil, link: LinkTarget? = nil
  ) async throws(GatewayStartupError) {
    try hardening()
    do {
      try settings.validate()
    } catch {
      throw .setting(error)
    }
    let (database, clockGuard) = try GatewayStartup.open(stateDirectory: stateDirectory, clocks: clocks)
    let metrics = MetricRegistry(
      role: .gateway, nodeID: nil, startedAt: clocks.system.now().timeIntervalSince1970)
    let (listening, signal) = AsyncStream<Void>.makeStream()
    let listener: (@Sendable () async throws -> Void)?
    do {
      listener = try scrape.map { scrape in
        let configuration = ScrapeListener.Configuration(
          address: scrape.address, token: try ScrapeToken.loadOrCreate(inStateDirectory: stateDirectory),
          settings: scrape.settings)
        let application = try ScrapeListener.makeApplication(
          configuration: configuration, metrics: metrics, clock: clockGuard.rawClock, logger: logger
        ) { port in
          await onScrapeListening(port)
          signal.yield()
        }
        return { try await application.run() }
      }
    } catch {
      throw .metricsListener("\(error)")
    }
    let serve = { @Sendable () async throws(GatewayStartupError) in
      try await run(
        stateDirectory: stateDirectory, database: database, clockGuard: clockGuard, metrics: metrics,
        carrier: carrier, serverURL: serverURL, routes: routes, settings: settings, credentials: credentials,
        logger: logger, sleeper: sleeper, scrape: scrape?.settings, serving: serving, link: link)
    }
    guard let listener else { return try await serve() }
    do {
      try await withThrowingDiscardingTaskGroup { group in
        group.addTask {
          defer { signal.finish() }
          do {
            try await listener()
          } catch  where Task.isCancelled {
            return
          }
        }
        // A listener that ends before it listens has failed, or was canceled: either way the gateway stops.
        guard await signaled(listening) else { return }
        group.addTask {
          try await serve()
          // Stopped: the listener stops with it.
          throw CancellationError()
        }
      }
    } catch let error as GatewayStartupError {
      throw error
    } catch is CancellationError {
      return
    } catch {
      logger.error("metrics_listener_failed", metadata: ["error": "\(error)"])
      throw .metricsListener("\(error)")
    }
  }

  /// Whether `stream` yields before it finishes.
  private static func signaled(_ stream: AsyncStream<Void>) async -> Bool {
    for await _ in stream { return true }
    return false
  }

  /// The gateway on its open `database`: enrolled when it has not been, then serving until the task is canceled.
  private static func run(
    stateDirectory: String, database: Database, clockGuard: ClockGuard, metrics: MetricRegistry,
    carrier: any SessionCarrier & EnrollmentTransport, serverURL: URL, routes: ModelRoutes,
    settings: GatewaySettings, credentials: any CredentialSource, logger: Logger,
    sleeper: any Clock<Duration>,
    scrape: ScrapeSettings?, serving: (@Sendable (Gateway) -> Void)?, link: LinkTarget?
  ) async throws(GatewayStartupError) {
    let alerts = AlertSink(metrics: metrics, clock: clockGuard.clock, logger: logger)
    let clock = GatewayClock(clockGuard: clockGuard, alerts: alerts, metrics: metrics, logger: logger)
    if try GatewayEnrollment.isNeeded(stateDirectory: stateDirectory, database: database) {
      var enrollment = GatewayEnrollment(
        stateDirectory: stateDirectory, database: database, transport: carrier, clockGuard: clockGuard,
        clockOffsetRefuseMilliseconds: clockOffsetRefuseMilliseconds, alerts: alerts, logger: logger)
      try await enrollment.run(clock: sleeper)
    }
    let gateway = try Gateway(
      stateDirectory: stateDirectory, database: database, clock: clock, routes: routes, settings: settings,
      credentials: credentials, transport: upstreamTransport(settings), metrics: metrics, alerts: alerts,
      logger: logger)
    // Zeroed however the run ends.
    defer { gateway.upstream.close() }
    settings.warnOfChanges(logger, others: scrape?.values ?? [])
    let identity = gateway.identity.session
    let (roster, sessions, requests) = (gateway.roster, gateway.sessions, gateway.requests)
    let coordinator = SessionClient(
      identity: identity, roster: roster, carrier: carrier, clock: clockGuard.clock,
      signingClock: clockGuard.rawClock, logger: logger)
    let directory = coordinatorDirectory(in: coordinator, serverURL: serverURL, logger: logger)
    // Caught up once before it serves, so a restarted gateway does not answer on its stored roster for a whole
    // interval; one it cannot read keeps the stored roster, while that is within its bound.
    await refresh(roster, through: directory, logger: logger)
    let head = roster.held.head
    logger.info(
      "gateway_started",
      metadata: [
        "node_id": "\(identity.id)", "roster_version": "\(head.rosterVersion)",
        "epoch": "\(head.document.epoch)",
        "development": "true", "routes": "\(routes.routes.count)",
      ])
    serving?(gateway)
    // The gateway's one dialer, as its sessions take one observer.
    let dialer = link.map { target in
      LinkDialer(
        gateway: gateway, target: target, settings: settings, alerts: alerts, logger: logger,
        timer: LinkTimer(sleeper),
        refreshRoster: { await refresh(roster, through: directory, logger: logger) })
    }
    await withTaskGroup { group in
      if let dialer { group.addTask { await dialer.run() } }
      group.addTask {
        while (try? await sleeper.sleep(for: sweepInterval)) != nil {
          sessions.sweep()
          requests.sweep()
          roster.exportMetrics()
          clock.checkpoint()
        }
      }
      group.addTask {
        while (try? await sleeper.sleep(for: .seconds(settings.rosterRefreshSeconds))) != nil {
          await refresh(roster, through: directory, logger: logger)
        }
      }
    }
    requests.endAll(because: .stopped)
    sessions.closeAll()
    await coordinator.close()
    clock.flush()
    logger.info("gateway_stopped")
  }

  /// Reads the directory in the gateway's session with the coordinator, logging a read that got no roster.
  private static func refresh(
    _ roster: GatewayRoster, through directory: any DirectoryCarrier, logger: Logger
  ) async {
    do throws(ClientFailure) {
      try await roster.refresh(through: directory)
    } catch {
      logger.warning("roster_refresh_failed", metadata: ["reason": "\(error.reason)"])
    }
  }
}

/// An enrolled gateway, composed: its identity, its roster, its clock, its metrics, its client of the provider, its
/// model requests and its session table, answering its API's operations for the routes it serves.
struct Gateway: Sendable {
  let identity: GatewayIdentity
  let roster: GatewayRoster
  let clock: GatewayClock
  let metrics: MetricRegistry
  let upstream: UpstreamClient
  let requests: ModelRequests
  let sessions: GatewaySessions

  /// Loads the identity and roster `stateDirectory` holds (``GatewayStartup/load(stateDirectory:database:clockGuard:metrics:logger:)``),
  /// then the credential from `credentials`, and composes the model requests and the table over them, ending as
  /// `shutdown` every request a run before left running. Each roster adoption sweeps the table, then ends each
  /// request whose grant it ended.
  init(
    stateDirectory: String, database: Database, clock: GatewayClock, routes: ModelRoutes,
    settings: GatewaySettings, credentials: any CredentialSource, transport: any UpstreamTransport,
    metrics: MetricRegistry, alerts: AlertSink, logger: Logger,
    interleaving: GatewaySessions.Interleaving = GatewaySessions.Interleaving(),
    requestInterleaving: ModelRequests.Interleaving = ModelRequests.Interleaving()
  ) throws(GatewayStartupError) {
    let clockGuard = clock.clockGuard
    let loaded = try GatewayStartup.load(
      stateDirectory: stateDirectory, database: database, clockGuard: clockGuard, metrics: metrics,
      logger: logger)
    let upstream: UpstreamClient
    do {
      upstream = try UpstreamClient(
        transport: transport, credentials: credentials, alerts: alerts, logger: logger)
    } catch {
      throw .credential(error)
    }
    let requests: ModelRequests
    do {
      requests = try ModelRequests(
        gatewayID: loaded.identity.nodeID, routes: routes, roster: loaded.roster, clockGuard: clockGuard,
        database: database, upstream: upstream, settings: settings, metrics: metrics, alerts: alerts,
        logger: logger, interleaving: requestInterleaving)
    } catch {
      upstream.close()
      throw .storage(
        .sqlite(error as? SQLiteError ?? SQLiteError(kind: .other, code: 0, message: "\(error)")))
    }
    let handlers = GatewayHandlers()
    do {
      try GatewayAPI(
        routes: routes, roster: loaded.roster, clock: clockGuard.clock, metrics: metrics, requests: requests,
        usage: ModelUsage(database: database, settings: settings),
        reads: UsageReads(
          perMinute: settings.modelUsageReadsPerMinute, elapsed: { clockGuard.elapsed }, logger: logger)
      ).registerHandlers(on: handlers)
    } catch {
      upstream.close()
      throw .handlers("\(error)")
    }
    let sessions = GatewaySessions(
      identity: loaded.identity.session, roster: loaded.roster, clock: clock, database: database,
      settings: settings, handlers: handlers, requests: requests, metrics: metrics, alerts: alerts,
      logger: logger, standing: loaded.standing, interleaving: interleaving)
    // Weakly: the table and the requests hold the roster, so the roster holding them would keep them all, and the
    // database, alive.
    loaded.roster.onAdoption { [weak sessions, weak requests] held in
      sessions?.sweep()
      requests?.endUngranted(under: held.head)
    }
    identity = loaded.identity
    roster = loaded.roster
    self.clock = clock
    self.metrics = metrics
    self.upstream = upstream
    self.requests = requests
    self.sessions = sessions
  }
}

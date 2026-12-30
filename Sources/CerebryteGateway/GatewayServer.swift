import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging

/// A model gateway at work (docs/spec/gateway.md), under development trust only: it enrolls as a node when it has
/// not, opens its state, keeps its roster current through its own session with the coordinator, sweeps its session
/// table and its model requests and writes its clock mark on an interval, and holds the table for its routed sessions
/// until it is canceled. Nothing carries a session to it yet: its link to the coordinator comes later.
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

  /// Runs the gateway in `stateDirectory` against the coordinator at `coordinator` until the task is canceled, with
  /// the credential sealed in the state directory.
  public static func run(
    stateDirectory: String, coordinator: CoordinatorAddress, routes: ModelRoutes, settings: GatewaySettings,
    clocks: NodeClocks, logger: Logger
  ) async throws(GatewayStartupError) {
    try await run(
      stateDirectory: stateDirectory, carrier: APICarrier(address: coordinator, logger: logger),
      serverURL: coordinator.url, routes: routes, settings: settings,
      credentials: SealedCredentialSource(stateDirectory: stateDirectory), clocks: clocks, logger: logger,
      sleeper: ContinuousClock())
  }

  /// - Parameters:
  ///   - carrier: what reaches the coordinator: the enrollment, the directory outside a session, and the gateway's
  ///     session with it.
  ///   - credentials: where the credential the gateway sends to the provider comes from, read once the gateway is
  ///     enrolled and its state loaded; a start without one is refused.
  ///   - hardening: done first, before anything is read: ``GatewayStartup/harden(environment:)`` but in tests.
  ///   - serving: handed the gateway once it serves, as what carries sessions to it.
  static func run(
    stateDirectory: String, carrier: any SessionCarrier & EnrollmentTransport, serverURL: URL,
    routes: ModelRoutes, settings: GatewaySettings, credentials: any CredentialSource, clocks: NodeClocks,
    logger: Logger,
    sleeper: any Clock<Duration>,
    hardening: () throws(GatewayStartupError) -> Void = { () throws(GatewayStartupError) in
      try GatewayStartup.harden()
    },
    serving: (@Sendable (Gateway) -> Void)? = nil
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
    settings.warnOfChanges(logger)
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
    await withTaskGroup { group in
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
        usage: ModelUsage(database: database, settings: settings)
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

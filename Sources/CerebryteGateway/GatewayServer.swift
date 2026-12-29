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
/// table and writes its clock mark on an interval, and holds the table for its routed sessions until it is canceled.
/// Nothing carries a session to it yet: its link to the coordinator comes later.
public enum GatewayServer {
  /// How often the session table is swept, the standing judged again and the clock's mark written when due.
  static let sweepInterval: Duration = .seconds(5)
  /// How far the gateway's clock may be from the coordinator's as it enrolls: a worker's refuse limit.
  static let clockOffsetRefuseMilliseconds: Int64 = 5_000

  /// Runs the gateway in `stateDirectory` against the coordinator at `coordinator` until the task is canceled.
  public static func run(
    stateDirectory: String, coordinator: CoordinatorAddress, routes: ModelRoutes, settings: GatewaySettings,
    clocks: NodeClocks, logger: Logger
  ) async throws(GatewayStartupError) {
    try await run(
      stateDirectory: stateDirectory, carrier: APICarrier(address: coordinator, logger: logger),
      serverURL: coordinator.url, routes: routes, settings: settings, clocks: clocks, logger: logger,
      sleeper: ContinuousClock())
  }

  /// - Parameters:
  ///   - carrier: what reaches the coordinator: the enrollment, the directory outside a session, and the gateway's
  ///     session with it.
  ///   - serving: handed the gateway once it serves, as what carries sessions to it.
  static func run(
    stateDirectory: String, carrier: any SessionCarrier & EnrollmentTransport, serverURL: URL,
    routes: ModelRoutes, settings: GatewaySettings, clocks: NodeClocks, logger: Logger,
    sleeper: any Clock<Duration>, serving: (@Sendable (Gateway) -> Void)? = nil
  ) async throws(GatewayStartupError) {
    do {
      try settings.validate()
    } catch {
      throw .setting(error)
    }
    let (database, clockGuard) = try GatewayStartup.open(stateDirectory: stateDirectory, clocks: clocks)
    let metrics = MetricRegistry(
      // Nothing exports the gateway's registry yet: it stays in its process, as a client's does.
      role: .client, nodeID: nil, startedAt: clocks.system.now().timeIntervalSince1970)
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
      metrics: metrics, alerts: alerts, logger: logger)
    settings.warnOfChanges(logger)
    let identity = gateway.identity.session
    let (roster, sessions) = (gateway.roster, gateway.sessions)
    let coordinator = SessionClient(
      identity: identity, roster: roster, carrier: carrier, clock: clockGuard.clock,
      signingClock: clockGuard.rawClock, logger: logger)
    let directory = coordinatorDirectory(in: coordinator, serverURL: serverURL, logger: logger)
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
          roster.exportMetrics()
          clock.checkpoint()
        }
      }
      group.addTask {
        while (try? await sleeper.sleep(for: .seconds(settings.rosterRefreshSeconds))) != nil {
          do throws(ClientFailure) {
            try await roster.refresh(through: directory)
          } catch {
            logger.warning("roster_refresh_failed", metadata: ["reason": "\(error.reason)"])
          }
        }
      }
    }
    sessions.closeAll()
    await coordinator.close()
    clock.flush()
    logger.info("gateway_stopped")
  }
}

/// An enrolled gateway, composed: its identity, its roster, its clock and its session table, answering its API's
/// operations for the routes it serves.
struct Gateway: Sendable {
  let identity: GatewayIdentity
  let roster: GatewayRoster
  let clock: GatewayClock
  let sessions: GatewaySessions

  /// Loads the identity and roster `stateDirectory` holds (``GatewayStartup/load(stateDirectory:database:clockGuard:metrics:logger:)``)
  /// and composes the table over them. Each roster adoption sweeps the table.
  init(
    stateDirectory: String, database: Database, clock: GatewayClock, routes: ModelRoutes,
    settings: GatewaySettings,
    metrics: MetricRegistry, alerts: AlertSink, logger: Logger
  ) throws(GatewayStartupError) {
    let clockGuard = clock.clockGuard
    let loaded = try GatewayStartup.load(
      stateDirectory: stateDirectory, database: database, clockGuard: clockGuard, metrics: metrics,
      logger: logger)
    let handlers = GatewayHandlers()
    do {
      try GatewayAPI(routes: routes, roster: loaded.roster, clock: clockGuard.clock, metrics: metrics)
        .registerHandlers(on: handlers)
    } catch {
      throw .handlers("\(error)")
    }
    let sessions = GatewaySessions(
      identity: loaded.identity.session, roster: loaded.roster, clock: clock, database: database,
      settings: settings, handlers: handlers, metrics: metrics, alerts: alerts, logger: logger,
      standing: loaded.standing)
    // Weakly: the table holds the roster, so the roster holding the table would keep both, and the database, alive.
    loaded.roster.onAdoption { [weak sessions] _ in sessions?.sweep() }
    identity = loaded.identity
    roster = loaded.roster
    self.clock = clock
    self.sessions = sessions
  }
}

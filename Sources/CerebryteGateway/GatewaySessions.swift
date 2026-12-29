import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The gateway's side of its routed sessions (docs/spec/gateway.md, "Sessions"): the session table, answering hellos
/// for the model service as the gateway's roster id, and each request a frame carries answered through its operation's
/// handler for the session's peer. A hello is refused with the clock's reason while the clock refuses new work, and
/// `session_unavailable` while the gateway's standing is not ``GatewayStanding/serving`` or its roster is past the
/// bound, before anything of it is checked or recorded. A request is refused with the clock's reason likewise, inside
/// its session. The standing is judged again at each hello, request and sweep: once it leaves serving, every session
/// ends, `gateway_standing_changed` is logged and `gateway_not_serving` raised, once each time.
final class GatewaySessions: Sendable {
  let store: SessionStore
  private let identity: SessionIdentity
  private let roster: GatewayRoster
  private let clock: GatewayClock
  private let dispatcher: GatewayDispatcher
  private let alerts: AlertSink
  private let logger: Logger
  private let standing: Mutex<GatewayStanding>

  init(
    identity: SessionIdentity, roster: GatewayRoster, clock: GatewayClock, database: Database,
    settings: GatewaySettings, handlers: GatewayHandlers, metrics: MetricRegistry, alerts: AlertSink,
    logger: Logger, standing: GatewayStanding
  ) {
    let clockGuard = clock.clockGuard
    let elapsed = { @Sendable in clockGuard.elapsed }
    store = SessionStore(
      settings: settings.sessions, clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { roster.held.sessionTrust }, replayStore: SQLiteReplayStore(database: database),
      metrics: metrics, alerts: alerts, logger: logger, service: .model,
      rateLimits: RateLimits(
        settings: settings.rateLimits, elapsed: elapsed, metrics: metrics, alerts: alerts, logger: logger),
      verifications: VerificationSlots(
        maximum: settings.rateLimits.verificationsMaximum, elapsed: elapsed, metrics: metrics, logger: logger),
      elapsed: elapsed)
    self.identity = identity
    self.roster = roster
    self.clock = clock
    dispatcher = GatewayDispatcher(handlers: handlers, logger: logger)
    self.alerts = alerts
    self.logger = logger
    self.standing = Mutex(standing)
  }

  /// Checks `hello`, which arrived on `origin`, and answers the accept; the session is `origin`'s.
  func open(_ hello: Data, from origin: RequestOrigin) throws(GatewayProblem) -> Data {
    if let reason = clock.refusalReason {
      store.refused(reason, afterSignature: false)
      throw .clockRefused(reason: reason)
    }
    guard judge() == .serving, roster.isFresh(at: wholeSeconds(clock.clockGuard.clock.now())) else {
      store.refused(GatewayProblem.sessionUnavailable.reason, afterSignature: false)
      throw .sessionUnavailable
    }
    do {
      return try store.open(hello, as: identity, from: origin)
    } catch {
      throw .session(error)
    }
  }

  /// Takes one frame from `origin` and answers the frame to send back; nil when there is none, after a finish or a
  /// close.
  func exchange(_ frame: Data, from origin: RequestOrigin) async throws(GatewayProblem) -> Data? {
    let outcome: FrameOutcome
    do {
      outcome = try store.receive(frame, from: origin)
    } catch {
      throw .session(error)
    }
    switch outcome {
    case .opened, .closed:
      return nil
    case .ending(let close):
      return close
    case .request(let request, let exchange):
      // The coordinator's SessionService.exchange, less the withdrawal of a claim; a seam both could share is #332.
      let response: SessionResponse
      if let wait = store.rateLimits?.charge(.request, to: exchange.peer) {
        response = GatewayProblem.session(.rateLimited(retryAfterSeconds: wait)).sessionResponse
      } else if let reason = clock.refusalReason {
        response = GatewayProblem.clockRefused(reason: reason).sessionResponse
      } else if judge() != .serving {
        response = GatewayProblem.sessionUnavailable.sessionResponse
      } else {
        response = await dispatcher.answer(request, in: exchange)
      }
      do {
        return try store.respond(
          response, to: exchange, fallback: GatewayProblem.responseTooLarge.sessionResponse)
      } catch {
        throw .session(error)
      }
    }
  }

  /// Judges the standing again, then ends every session that has to end now. Run on an interval and after each roster
  /// adoption.
  func sweep() {
    judge()
    store.sweep()
  }

  /// Ends every session, as the gateway stops.
  func closeAll() { store.closeAll(.shutdown) }

  /// The gateway's standing under the roster held now. A change is logged; leaving serving ends every session and
  /// raises `gateway_not_serving`.
  @discardableResult
  private func judge() -> GatewayStanding {
    let held = roster.held.head
    let now = GatewayStanding(of: identity.id, in: held, at: wholeSeconds(clock.clockGuard.clock.now()))
    let before = standing.withLock { standing in
      defer { standing = now }
      return standing
    }
    guard now != before else { return now }
    let metadata: Logger.Metadata = [
      "standing": "\(now.rawValue)", "previous": "\(before.rawValue)",
      "roster_version": "\(held.rosterVersion)",
    ]
    if now == .serving {
      logger.info("gateway_standing_changed", metadata: metadata)
    } else {
      logger.warning("gateway_standing_changed", metadata: metadata)
    }
    if before == .serving {
      store.closeAll(.rosterEntryChanged)
      alerts.raise(
        .gatewayNotServing, ["standing": "\(now.rawValue)", "roster_version": "\(held.rosterVersion)"])
    }
    return now
  }
}

import CerebryteJobs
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
/// its session, and `session_unavailable` while the gateway is not serving, after which every session ends. The
/// standing is judged again at each hello, before and after the table holds it, at each finish, request and sweep:
/// while it is not serving no session is held, and once it leaves serving `gateway_standing_changed` is logged and
/// `gateway_not_serving` raised, once each time, and every model request ends `shutdown`; none starts until it serves
/// again.
final class GatewaySessions: Sendable {
  /// Points where a test runs something of its own, to fix the order of what would otherwise race; nothing outside the
  /// tests sets one.
  struct Interleaving: Sendable {
    /// After a hello passed the standing check, before the table holds it.
    var afterStandingChecked: @Sendable () -> Void = {}
    /// After a request passed the standing check, before its handler answers it.
    var afterRequestJudged: @Sendable () -> Void = {}
  }

  let store: SessionStore
  private let identity: SessionIdentity
  private let roster: GatewayRoster
  private let clock: GatewayClock
  private let dispatcher: GatewayDispatcher
  private let alerts: AlertSink
  private let metrics: MetricRegistry
  private let logger: Logger
  /// The standing as last judged, and the sequence of the change that set it.
  private let standing: Mutex<(standing: GatewayStanding, sequence: UInt64)>
  private let requests: ModelRequests
  private let interleaving: Interleaving
  private let observers: Observers

  /// Who is told of the table's ends and of the standing's changes: what carries the sessions, one of each, set once.
  private final class Observers: Sendable {
    private let held = Mutex<
      (ended: (@Sendable ([OwnEnd]) -> Void)?, standing: (@Sendable (GatewayStanding, UInt64) -> Void)?)
    >((nil, nil))

    var ended: (@Sendable ([OwnEnd]) -> Void)? { held.withLock { $0.ended } }

    var standing: (@Sendable (GatewayStanding, UInt64) -> Void)? { held.withLock { $0.standing } }

    func observeEnds(_ observer: @escaping @Sendable ([OwnEnd]) -> Void) {
      held.withLock {
        precondition($0.ended == nil, "the table's ends are observed once")
        $0.ended = observer
      }
    }

    func observeStanding(_ observer: @escaping @Sendable (GatewayStanding, UInt64) -> Void) {
      held.withLock {
        precondition($0.standing == nil, "the standing is observed once")
        $0.standing = observer
      }
    }
  }

  init(
    identity: SessionIdentity, roster: GatewayRoster, clock: GatewayClock, database: Database,
    settings: GatewaySettings, handlers: GatewayHandlers, requests: ModelRequests, metrics: MetricRegistry,
    alerts: AlertSink, logger: Logger, standing: GatewayStanding, interleaving: Interleaving = Interleaving()
  ) {
    let clockGuard = clock.clockGuard
    let elapsed = { @Sendable in clockGuard.elapsed }
    let observers = Observers()
    self.observers = observers
    store = SessionStore(
      settings: settings.sessions, clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { roster.held.sessionTrust }, replayStore: SQLiteReplayStore(database: database),
      metrics: metrics, alerts: alerts, logger: logger, frameFreshness: JobObjects.heartbeatFreshness,
      service: .model,
      rateLimits: RateLimits(
        settings: settings.rateLimits, elapsed: elapsed, metrics: metrics, alerts: alerts, logger: logger),
      verifications: VerificationSlots(
        maximum: settings.rateLimits.verificationsMaximum, elapsed: elapsed, metrics: metrics, logger: logger),
      elapsed: elapsed, ownEnded: { observers.ended?($0) })
    self.identity = identity
    self.roster = roster
    self.clock = clock
    dispatcher = GatewayDispatcher(handlers: handlers, logger: logger)
    self.alerts = alerts
    self.metrics = metrics
    self.logger = logger
    self.standing = Mutex((standing, 0))
    self.requests = requests
    self.interleaving = interleaving
  }

  /// Checks `hello`, which arrived on `origin`, and answers the accept; the session is `origin`'s. Every hello is
  /// counted in `handshakes_total` once: one the gateway refuses before the table takes it, as refused here; any
  /// other by the table, refused, opened at its finish, or unfinished, as one the gateway refuses just after the
  /// table took it is, its session ending with every other.
  func open(_ hello: Data, from origin: RequestOrigin) throws(GatewayProblem) -> Data {
    try openSession(hello, from: origin).accept
  }

  /// ``open(_:from:)``, answering with the accept the id of the session the table holds for it.
  func openSession(_ hello: Data, from origin: RequestOrigin) throws(GatewayProblem) -> (
    id: SessionID, accept: Data
  ) {
    if let reason = clock.refusalReason {
      store.refused(reason, afterSignature: false)
      countRefusedHandshake()
      throw .clockRefused(reason: reason)
    }
    guard closingUnlessServing(), roster.isFresh(on: clock.clockGuard.clock) else {
      store.refused(GatewayProblem.sessionUnavailable.reason, afterSignature: false)
      countRefusedHandshake()
      throw .sessionUnavailable
    }
    interleaving.afterStandingChecked()
    let opened: (id: SessionID, accept: Data)
    do {
      opened = try store.openSession(hello, as: identity, from: origin)
    } catch {
      throw .session(error)
    }
    // A roster adopted while the table took the hello may have ended the standing: the session it holds ends too,
    // and the hello, recorded and its signer's signature verified, is refused as one refused after its signatures.
    guard closingUnlessServing() else {
      refusedAfterSignatures(hello)
      throw .sessionUnavailable
    }
    return opened
  }

  /// Tells `observer` of each of the table's sessions that ends, as it ends and before the call that ended it returns:
  /// a session a frame ends is told before the frame's answer is given. What carries the sessions sets it, once; a
  /// second is a programming error.
  func observeEnds(_ observer: @escaping @Sendable ([OwnEnd]) -> Void) { observers.observeEnds(observer) }

  /// Tells `observer` of each change of the standing with its sequence, 1 for the first change and one more for each
  /// after, once the standing's lock is let go, so it may call back into the sessions. A change away from serving is
  /// told only once every session has ended and each end was told through ``observeEnds(_:)``, so what carries the
  /// sessions sends their ends before it closes; one judged as a request is answered through
  /// ``answerTellingLater(_:in:)``, only once what carries that answer tells it. Two changes judged at once may be
  /// told in either order, so an observer acts on the latest only: one told with a lower sequence than the last it
  /// acted on is stale, and is dropped. What carries the sessions sets it, once; a second is a programming error.
  func observeStanding(_ observer: @escaping @Sendable (GatewayStanding, UInt64) -> Void) {
    observers.observeStanding(observer)
  }

  /// The standing as last judged.
  var standingNow: GatewayStanding { standing.withLock { $0.standing } }

  /// The standing as last judged, with the sequence of the change that set it: 0 for the standing the sessions were
  /// made with.
  var standingJudged: (standing: GatewayStanding, sequence: UInt64) { standing.withLock { $0 } }

  /// Logs `session_refused` for `hello`, every time. The table counts it, as its session ended unfinished.
  private func refusedAfterSignatures(_ hello: Data) {
    let peer: String? =
      if let object = try? SignedObject(parsing: hello), case .rosterKey(let id) = object.header.signer {
        id
      } else {
        nil
      }
    store.refused(GatewayProblem.sessionUnavailable.reason, peer: peer, afterSignature: true)
  }

  /// Counts a hello the gateway refused itself, which the table counts nothing for.
  private func countRefusedHandshake() {
    metrics.increment(MetricCatalog.handshakesTotal, labels: [LabelValue(HandshakeResult.refused)])
  }

  /// Takes one frame from `origin` and answers the frame to send back; nil when there is none, after a finish or a
  /// close. A frame over the largest a frame may be is refused 413 `body_too_large`, as the coordinator refuses it,
  /// before anything of it is read. The link's carrier bounds what it reads to that size, and screens the header
  /// through ``SessionStore/screen(_:from:)`` before it reads the body, as the coordinator's API does: by then the
  /// whole frame is in memory.
  func exchange(_ frame: Data, from origin: RequestOrigin) async throws(GatewayProblem) -> Data? {
    switch try receive(frame, from: origin) {
    case .answered(let answer): answer
    case .request(let request, let exchange): try await answer(request, in: exchange)
    }
  }

  /// A frame the table took: answered already, or a request its handler is still to answer.
  enum ReceivedFrame: Sendable {
    /// The frame to send back; nil for none.
    case answered(Data?)
    /// A request, to answer through ``answer(_:in:)``.
    case request(SessionRequest, SessionExchange)
  }

  /// The first step of ``exchange(_:from:)``, which waits for nothing: the frame opened in the table, as the frames
  /// of one session must be, in the order they came.
  func receive(_ frame: Data, from origin: RequestOrigin) throws(GatewayProblem) -> ReceivedFrame {
    guard frame.count <= Frame.maximumCount else { throw .bodyTooLarge }
    let outcome: FrameOutcome
    do {
      outcome = try store.receive(frame, from: origin)
    } catch {
      throw .session(error)
    }
    switch outcome {
    case .opened:
      // A roster adopted while the finish was checked may have ended the standing: the session ends, refused, and
      // logged as a refusal after its signatures. The table counted it opened, so it is counted nothing more.
      guard closingUnlessServing() else {
        store.refused(GatewayProblem.sessionUnavailable.reason, afterSignature: true)
        throw .sessionUnavailable
      }
      return .answered(nil)
    case .closed:
      return .answered(nil)
    case .ending(let close):
      return .answered(close)
    case .request(let request, let exchange):
      return .request(request, exchange)
    }
  }

  /// The rest of ``exchange(_:from:)``: `request` answered in its session, and the frame to send back.
  func answer(_ request: SessionRequest, in exchange: SessionExchange) async throws(GatewayProblem) -> Data? {
    let answered = try await answerTellingLater(request, in: exchange)
    answered.tell?()
    return answered.frame
  }

  /// A request's answer, and the change of the standing judged as it was given, not yet told.
  struct Answered: Sendable {
    /// The frame to send back; nil for none.
    let frame: Data?
    /// Tells the change of the standing judged as the answer was given, once the sessions it ended have ended; nil
    /// when the answer judged the gateway serving, with nothing to tell. Called once.
    let tell: (@Sendable () -> Void)?
  }

  /// ``answer(_:in:)``, the change of the standing it judged left to tell: what carries the answer tells it once the
  /// answer is written, or can no longer be, so the end of the request's own session, held for that answer, goes
  /// before what the change brings, such as a link closed as the gateway no longer serves. A refusal the table gives
  /// tells it at once.
  func answerTellingLater(
    _ request: SessionRequest, in exchange: SessionExchange
  ) async throws(GatewayProblem) -> Answered {
    // The coordinator's SessionService.exchange, less the withdrawal of a claim; a seam both could share is #332.
    let response: SessionResponse
    let ending: Judged?
    if let wait = store.rateLimits?.charge(.request, to: exchange.peer) {
      response = GatewayProblem.session(.rateLimited(retryAfterSeconds: wait)).sessionResponse
      ending = nil
    } else if let reason = clock.refusalReason {
      response = GatewayProblem.clockRefused(reason: reason).sessionResponse
      ending = nil
    } else if let judged = notServing() {
      // Answered in the session, which then ends with every other.
      response = GatewayProblem.sessionUnavailable.sessionResponse
      ending = judged
    } else {
      interleaving.afterRequestJudged()
      let answered = await dispatcher.answer(request, in: exchange)
      // A roster adopted while the handler ran may have ended the standing: its answer is not sent.
      if let judged = notServing() {
        response = GatewayProblem.sessionUnavailable.sessionResponse
        ending = judged
      } else {
        response = answered
        ending = nil
      }
    }
    // Every session ends once the answer is given, or failed; the change of the standing judged is told after.
    let answer: Data?
    do {
      answer = try store.respond(
        response, to: exchange, fallback: GatewayProblem.responseTooLarge.sessionResponse)
    } catch {
      if let ending { closingUnlessServing(after: ending) }
      throw .session(error)
    }
    guard let ending else { return Answered(frame: answer, tell: nil) }
    return Answered(frame: answer, tell: closeUnlessServing(after: ending).untold)
  }

  /// Judges the standing again, then ends every session that has to end now: all of them while the gateway is not
  /// serving. Run on an interval and after each roster adoption.
  func sweep() {
    closingUnlessServing()
    store.sweep()
  }

  /// Ends every session, as the gateway stops.
  func closeAll() { store.closeAll(.shutdown) }

  /// Whether the gateway is serving, ending every session when it is not. A change of the standing, this one's or
  /// `pending`, one judged earlier and not yet told, is told only once the sessions ended, so what carries them sends
  /// each end before it closes.
  @discardableResult
  private func closingUnlessServing(after pending: Judged? = nil) -> Bool {
    let (serving, untold) = closeUnlessServing(after: pending)
    untold()
    return serving
  }

  /// ``closingUnlessServing(after:)``, the changes of the standing left to tell, in order, through `untold`.
  private func closeUnlessServing(after pending: Judged?) -> (serving: Bool, untold: @Sendable () -> Void) {
    let judged = judge()
    if judged.standing != .serving { store.closeAll(.rosterEntryChanged) }
    let untold = { @Sendable [self] in
      if let pending { tell(pending) }
      tell(judged)
    }
    return (judged.standing == .serving, untold)
  }

  /// Nil while the gateway is serving, a change of it told; otherwise the standing judged, a change of it for
  /// ``closingUnlessServing(after:)`` to tell once the sessions ended.
  private func notServing() -> Judged? {
    let judged = judge()
    guard judged.standing != .serving else {
      tell(judged)
      return nil
    }
    return judged
  }

  /// A standing judged, and the sequence of the change it made; nil when it changed nothing.
  private struct Judged: Sendable {
    let standing: GatewayStanding
    let change: UInt64?
  }

  /// Tells the observer of the change `judged` made, if it made one.
  private func tell(_ judged: Judged) {
    if let change = judged.change { observers.standing?(judged.standing, change) }
  }

  /// The gateway's standing under the roster held now. The roster is read, the standing judged and stored, and a
  /// change logged under one lock, so concurrent judges take the rosters in the order they were adopted and a change
  /// is logged once, never undone by a judge of an older roster. Leaving serving raises `gateway_not_serving` and
  /// ends every model request, `standing_ended`; coming back to it lets them start again. The change is for the caller
  /// to tell, through ``tell(_:)``, outside the lock.
  private func judge() -> Judged {
    let key = identity.key.publicKey.rawRepresentation
    let (now, change) = standing.withLock { standing -> (GatewayStanding, UInt64?) in
      let held = roster.held.head
      let now = GatewayStanding(
        of: identity.id, key: key, in: held, on: clock.clockGuard.clock)
      let before = standing.standing
      guard now != before else { return (now, nil) }
      standing = (now, standing.sequence + 1)
      let metadata: Logger.Metadata = [
        "standing": "\(now.rawValue)", "previous": "\(before.rawValue)",
        "roster_version": "\(held.rosterVersion)", "content_hash": "\(held.contentHash.lowercaseHex)",
      ]
      if now == .serving {
        logger.info("gateway_standing_changed", metadata: metadata)
      } else {
        logger.warning("gateway_standing_changed", metadata: metadata)
      }
      if before == .serving {
        alerts.raise(
          .gatewayNotServing, ["standing": "\(now.rawValue)", "roster_version": "\(held.rosterVersion)"])
        requests.endAll(because: .standingEnded)
      } else if now == .serving {
        requests.resume()
      }
      return (now, standing.sequence)
    }
    return Judged(standing: now, change: change)
  }
}

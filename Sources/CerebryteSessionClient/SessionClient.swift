import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// Why a session the client held ended. Raw values are stable log and metric labels.
public enum ClientSessionEnd: String, CaseIterable, Sendable {
  /// The client closed it at exit.
  case closed
  /// The coordinator sent `close`.
  case peerClosed = "peer_closed"
  /// A frame did not open here, or the coordinator refused the client's.
  case frameRejected = "frame_rejected"
  /// The coordinator no longer holds the session, as after a restart.
  case sessionUnknown = "session_unknown"
  /// The coordinator's entry in the client's roster changed.
  case rosterEntryChanged = "roster_entry_changed"
  /// The epoch of the client's roster changed.
  case epochChanged = "epoch_changed"
  /// The client's roster no longer lists the responder as an active node holding `node.route`.
  case responderNotRouting = "responder_not_routing"
  /// The client's roster no longer lists the responder as an active node holding the serving permission of the
  /// client's service, `node.model.serve` for a model gateway.
  case responderNotServing = "responder_not_serving"
  /// The client's roster is past the freshness bound, even after asking the directory for a newer one.
  case rosterStale = "client_roster_stale"
  /// A session kept with the roster past the bound grew older than the client keeps one for.
  case sessionAged = "client_session_aged"
  /// Less than the reopen margin was left of the maximum age the coordinator's accept stated, so the client closed
  /// it before it opened the next.
  case expiring
  /// 2^32 frames were sealed or opened in one direction.
  case frameLimit = "frame_limit"
  /// The coordinator refused an exchange for another reason.
  case exchangeRefused = "exchange_refused"
  /// No answer came back to a request, so the two ends may be out of step.
  case unreachable
}

/// Which responder a ``SessionClient`` opens its sessions to (docs/spec/session.md, "The client").
public enum SessionResponderChoice: Equatable, Sendable {
  /// The coordinator, by the responder hint it answers, holding `node.route`.
  case coordinator
  /// The node with roster id `id`, named by the caller, holding the permission of `service`: no hint is asked for.
  /// The client refuses a node whose roster id is `coordinator` as ``ClientFailure/responderNotServing(_:)``
  /// before it sends anything, as that hello's audience would be the coordinator's own.
  case serving(RoutedService, id: String)

  /// The service the client's sessions open.
  var service: ResponderService {
    switch self {
    case .coordinator: .coordinator
    case .serving(let service, _): service.service
    }
  }
}

/// The client's side of its session with one responder (docs/spec/session.md, "The client"): the coordinator, or a
/// node the caller names for a routed service, each in a client of its own. It opens a session when it first needs
/// one: with a fresh roster, caught up through the directory when it is not, and only to the responder the hint names,
/// or the caller named, once its own roster lists that responder as an active node holding the service's permission,
/// `node.route` for the coordinator. It carries one request at a time, in the order they were made. When the
/// coordinator no longer holds the session or a frame is refused, it opens a new one once and sends the request again,
/// unless made to leave every resend to its caller. Before each request it closes the session, then opens a new one,
/// once less than its margin and lead is left of the maximum age the accept stated. It refreshes a roster past the
/// bound, and closes the session if the responder's entry in its roster or the roster's epoch changed since the
/// handshake, or the responder no longer holds the service's permission. A `close` sent before a new hello is sent
/// again when no answer comes back, up to its close retries. ``close()`` sends `close`. Nothing of a session is
/// written anywhere.
public actor SessionClient {
  /// The range of a reopen margin, in seconds, that a setting of it is held to.
  public static let reopenMarginSecondsRange: ClosedRange<Int64> = 5...300
  /// The reopen margin a client takes unless given another, in seconds.
  public static let defaultReopenMarginSeconds: Int64 = 30
  /// The range of the close retries, that a setting of them is held to.
  public static let closeRetriesRange: ClosedRange<Int64> = 0...5
  /// How many times a client sends a `close` again before a new hello, unless given another number.
  public static let defaultCloseRetries: Int64 = 2
  /// The longest a `close` before a new hello takes, its retries included, on the client's monotonic clock: the
  /// library carrier's limit on one request, so retries never multiply it.
  public static let closeDeadline: Duration = .seconds(60)

  private struct OpenSession {
    let session: InitiatorSession
    /// The responder's entry and the epoch in the roster the accept was checked under.
    let entry: RosterIdentity?
    let epoch: UInt64
    /// Its age on the client's monotonic clock, timed from before its hello was made.
    let age: @Sendable () -> Duration
    /// The maximum age its accept stated; nil when it stated none.
    let maximumAge: Duration?
    /// The time since its accept passed its checks, on the same clock.
    let sinceAccept: @Sendable () -> Duration
  }

  private enum Exchanged {
    case response(SessionResponse)
    /// The session ended, after the request frame left the client when `sent`; when it `reopens`, a new session
    /// carries the request once more.
    case ended(ClientSessionEnd, ClientFailure, reopens: Bool, sent: Bool)
    /// The request could not be sealed, and nothing changed: the session goes on.
    case unsealed(ClientFailure)
  }

  private let identity: SessionIdentity
  private let roster: any SessionRoster
  private let carrier: any SessionCarrier
  private let responderChoice: SessionResponderChoice
  private let clock: any VerifyingClock
  private let signingClock: any SigningClock
  private let logger: Logger
  private let monotonic: any Clock<Duration>
  private let resends: Bool
  private let staleRosterSessionMaximumAge: Duration?
  private let reopenMargin: Duration
  private let reopenLead: Duration
  private let closeRetries: Int64
  private let onSessionOpened: (@Sendable (OpenedSession) -> Void)?
  private let onSessionEnded: (@Sendable (ClientSessionEnd) -> Void)?
  private var current: OpenSession?
  private var isClosed = false
  /// Whether a call holds the turn, and the calls waiting for it, oldest first.
  private var isBusy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  /// - Parameters:
  ///   - monotonic: what each handshake is timed on, for the clock offset, and each session's age measured on: a clock
  ///     that never steps and keeps counting while the device sleeps or the process is suspended, as
  ///     `ContinuousClock` does on Darwin and on Linux (docs/spec/session.md, "The client").
  ///   - onSessionOpened: handed each session as it opens, a new one after the coordinator lost the last included, so
  ///     its caller can warn of the clock offset as it chooses.
  ///   - responder: whom every session opens to: the coordinator unless the caller names a node.
  public init(
    identity: SessionIdentity, roster: any SessionRoster, carrier: any SessionCarrier,
    responder: SessionResponderChoice = .coordinator, clock: any VerifyingClock & SigningClock,
    logger: Logger, monotonic: any Clock<Duration> = ContinuousClock(),
    onSessionOpened: (@Sendable (OpenedSession) -> Void)? = nil
  ) {
    self.init(
      identity: identity, roster: roster, carrier: carrier, responder: responder, clock: clock,
      signingClock: clock, logger: logger, monotonic: monotonic, onSessionOpened: onSessionOpened)
  }

  /// - Parameters:
  ///   - clock: what the coordinator's handshake and roster are judged by.
  ///   - signingClock: what each hello and finish is issued at.
  ///   - resends: whether a request is sent once more in a new session when its session ends under it as
  ///     docs/spec/session.md, "The client", lists. When not, the session still ends, the failure is answered as it
  ///     would be after a second attempt, and the next request opens a new session: what to send again is the
  ///     caller's.
  ///   - staleRosterSessionMaximumAge: how long after its hello, by `monotonic`, the open session is kept when the
  ///     roster stays past the bound after asking the directory. Kept, it is judged against the roster held, and ends
  ///     as `client_session_aged` once older, if nothing ends it first. When nil, it is not kept: it ends as
  ///     `client_roster_stale`. Either way no session opens past the bound.
  ///   - reopenMargin: how much of the maximum age an accept states must be left for the session to carry a
  ///     request: with less, the client closes it, then opens a new one. It is capped at a tenth of the stated age,
  ///     so a short session keeps most of its life. A setting of it is held to ``reopenMarginSecondsRange``.
  ///   - reopenLead: how much more must be left beside the margin, such as the longest a request may wait for its
  ///     answer, so that wait fits in the session. It is dropped when it is at least half the stated age, so a short
  ///     session is not reopened after almost every request.
  ///   - closeRetries: how many times a `close` sent before a new hello is sent again when no answer comes back, all
  ///     within ``closeDeadline``. A setting of it is held to ``closeRetriesRange``.
  ///   - onSessionEnded: handed why each session ended, as it ends.
  ///   - responder: whom every session opens to: the coordinator unless the caller names a node. One client holds
  ///     sessions with one responder.
  public init(
    identity: SessionIdentity, roster: any SessionRoster, carrier: any SessionCarrier,
    responder: SessionResponderChoice = .coordinator,
    clock: any VerifyingClock, signingClock: any SigningClock, logger: Logger,
    monotonic: any Clock<Duration> = ContinuousClock(), resends: Bool = true,
    staleRosterSessionMaximumAge: Duration? = nil,
    reopenMargin: Duration = .seconds(defaultReopenMarginSeconds), reopenLead: Duration = .zero,
    closeRetries: Int64 = defaultCloseRetries, onSessionOpened: (@Sendable (OpenedSession) -> Void)? = nil,
    onSessionEnded: (@Sendable (ClientSessionEnd) -> Void)? = nil
  ) {
    self.identity = identity
    self.roster = roster
    self.carrier = carrier
    responderChoice = responder
    self.clock = clock
    self.signingClock = signingClock
    self.logger = logger
    self.monotonic = monotonic
    self.resends = resends
    self.staleRosterSessionMaximumAge = staleRosterSessionMaximumAge
    self.reopenMargin = reopenMargin
    self.reopenLead = reopenLead
    self.closeRetries = closeRetries
    self.onSessionOpened = onSessionOpened
    self.onSessionEnded = onSessionEnded
  }

  /// Sends `request` inside the session, opening one first if none is open, and answers its response. Once a request
  /// frame may have left the client, any failure is ``ClientFailure/outcomeUnknown(_:)``: only an authenticated
  /// response says what became of the request. A frame the carrier never connected to send is no such frame. A request
  /// sent again after its frame left and then refused is an outcome unknown too, since the first may have run, unless
  /// it was refused `roster_changed`, which the coordinator refuses before recording anything of it.
  public func send(_ request: SessionRequest) async throws(ClientFailure) -> SessionResponse {
    await takeTurn()
    defer { passTurn() }
    guard !isClosed else { throw .closed }
    var reopened = false
    var sent = false
    while true {
      let session: OpenSession
      switch await opened() {
      case .success(let open): session = open
      case .failure(let error): throw sent ? .outcomeUnknown(error) : error
      }
      switch await exchange(request, in: session) {
      case .response(let response):
        // The same bytes sent again after they left: the first may have been carried out, and the refusal of the
        // second, checked again in full, as `replayed` or for the standing or budget it spent, says nothing of it.
        guard sent, let refusal = Self.refusal(response), !refusal.isRosterChanged else { return response }
        throw .outcomeUnknown(.refused(refusal))
      case .unsealed(let error):
        throw sent ? .outcomeUnknown(error) : error
      case .ended(let reason, let error, let reopens, let left):
        await end(session, reason, closing: .notSent)
        sent = sent || left
        guard resends, reopens, !reopened else { throw sent ? .outcomeUnknown(error) : error }
        reopened = true
      }
    }
  }

  /// Who answers the open session and how far apart the clocks were, opening a session first if none is open. Sends
  /// no request.
  public func openedSession() async throws(ClientFailure) -> OpenedSession {
    await takeTurn()
    defer { passTurn() }
    guard !isClosed else { throw .closed }
    return OpenedSession(try await openSession().session, service: responderChoice.service)
  }

  /// Closes the open session and opens a new one when it has less than its margin and lead left of the maximum age its
  /// accept stated, as a request would before it is sent, so a session left idle is renewed before the coordinator
  /// ends it. While a call holds the turn, as a request waiting for its answer does, it does nothing: a request in
  /// flight, such as a claim waiting for work, is never cut, and the next request checks again before it is sent.
  /// Throws only when it closed the session and could not open the next.
  public func renewIfExpiring() async throws(ClientFailure) {
    guard !isBusy, !isClosed, let current, isExpiring(current) else { return }
    isBusy = true
    defer { passTurn() }
    _ = try await openSession()
  }

  /// Sends `close` for the open session, if any, and ends the client: every later call is refused.
  public func close() async {
    await takeTurn()
    defer { passTurn() }
    guard !isClosed else { return }
    isClosed = true
    if let current { await end(current, .closed, closing: .sentOnce) }
  }

  // MARK: Opening

  /// The open session, closed first when the roster moved under it; a new one when none is open. A roster past the
  /// bound is refreshed first, so the session is checked against a current one, and ends the session if it stays
  /// past it, unless the session is kept past the bound: then, up to its maximum age, it is checked against the
  /// roster held.
  private func openSession() async throws(ClientFailure) -> OpenSession {
    if let current, isExpiring(current) {
      // Closed before the next hello, so the identity's other session is never the one ended to make room for it.
      await end(current, .expiring, closing: .confirmed)
    }
    if let current {
      let held: HeldRoster
      switch await freshRoster() {
      case .success(let fresh): held = fresh
      case .failure(let error):
        guard let maximumAge = staleRosterSessionMaximumAge, let stale = await roster.heldRoster() else {
          await end(current, .rosterStale, closing: .confirmed)
          throw error
        }
        // The coordinator's own maximum age is not relied on: one a newer roster revoked need not keep it.
        guard current.age() <= maximumAge else {
          await end(current, .sessionAged, closing: .confirmed)
          throw error
        }
        held = stale
      }
      guard let change = change(under: held, of: current) else { return current }
      await end(current, change, closing: .confirmed)
    }
    do {
      let opened = try await handshake()
      current = opened
      return opened
    } catch {
      logger.info(
        "session_refused",
        metadata: ["service": "\(responderChoice.service.rawValue)", "reason": "\(error.reason)"])
      throw error
    }
  }

  /// Whether `session` has less than the reopen margin and the lead left of the maximum age its accept stated, the
  /// margin capped at a tenth of that age and the lead dropped when it is at least half of it. Never for an accept that
  /// stated none: that session is left to the coordinator's refusal.
  private func isExpiring(_ session: OpenSession) -> Bool {
    guard let maximumAge = session.maximumAge else { return false }
    let lead = reopenLead < maximumAge / 2 ? reopenLead : .zero
    return maximumAge - session.sinceAccept() < min(reopenMargin, maximumAge / 10) + lead
  }

  /// Why `session` must close under `held`: the epoch, or the responder's entry, is not the one at the handshake,
  /// or the responder no longer holds the service's permission now, as when its binding expired or its role was
  /// edited.
  private func change(under held: HeldRoster, of session: OpenSession) -> ClientSessionEnd? {
    if held.head.document.epoch != session.epoch { return .epochChanged }
    if entry(of: session.session.responder, in: held) != session.entry { return .rosterEntryChanged }
    if !holdsService(session.session.responder, under: held) {
      switch responderChoice.service {
      case .coordinator: return .responderNotRouting
      case .model: return .responderNotServing
      }
    }
    return nil
  }

  private func opened() async -> Result<OpenSession, ClientFailure> {
    do {
      return .success(try await openSession())
    } catch {
      return .failure(error)
    }
  }

  private func freshRoster() async -> Result<HeldRoster, ClientFailure> {
    do {
      return .success(try await roster.fresh(through: carrier))
    } catch {
      return .failure(error)
    }
  }

  /// Opens a session: with a fresh roster, to a responder holding the service's permission; caught up once when the
  /// accept was signed under a newer roster or the hello under an epoch the coordinator has left, and shaken again once
  /// when the coordinator lost the pending session before the finish.
  private func handshake() async throws(ClientFailure) -> OpenSession {
    var caughtUp = false
    var finishResent = false
    while true {
      let (responder, held) = try await checkedResponder(under: try await roster.fresh(through: carrier))
      // Read before the initiator is made, so this reading falls outside the two that time the handshake for the clock
      // offset.
      let age = Self.stopwatch(monotonic)
      let initiator = try initiator(to: responder, under: held)
      guard let answer = try? await carrier.open(initiator.hello) else { throw .unreachable }
      switch answer {
      case .refused(let problem):
        guard problem.reason == SignedObjectRejection.staleEpoch.rawValue, !caughtUp else {
          throw .refused(problem)
        }
      case .answer(let accept):
        switch Self.check(accept, by: initiator) {
        case .success(let (session, finish)):
          // The session's age runs from just after the accept passed its checks, so this reading falls outside the
          // two that time the handshake for the clock offset. That is still before the coordinator starts its own
          // count, at the finish, so the client's measure runs ahead of the coordinator's, never behind it.
          let sinceAccept = Self.stopwatch(monotonic)
          switch try await send(finish: finish) {
          case nil:
            logOpened(session, under: held)
            onSessionOpened?(OpenedSession(session, service: responderChoice.service))
            return OpenSession(
              session: session, entry: entry(of: responder, in: held), epoch: held.head.document.epoch,
              age: age, maximumAge: session.maximumAgeSeconds.map { .seconds($0) }, sinceAccept: sinceAccept)
          case let problem? where problem.reason == ClientSessionEnd.sessionUnknown.rawValue && !finishResent:
            finishResent = true
            continue
          case let problem?:
            throw .refused(problem)
          }
        case .failure(.object(.rosterStale)) where !caughtUp:
          // Signed under a roster newer than the client's: catch up, and shake hands again.
          break
        case .failure(let rejection):
          throw .handshake(rejection)
        }
      }
      caughtUp = true
      try await roster.refresh(through: carrier)
    }
  }

  private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
  }

  private static func check(
    _ accept: Data, by initiator: SessionInitiator
  ) -> Result<(session: InitiatorSession, finish: Data), SessionRejection> {
    do {
      return .success(try initiator.accept(accept))
    } catch {
      return .failure(error)
    }
  }

  /// The responder the hint names, or the caller named, once `held` lists it as holding the service's permission;
  /// otherwise after asking the directory once for a newer roster that does. Either way the roster must still be
  /// fresh once the hint is back.
  private func checkedResponder(
    under held: HeldRoster
  ) async throws(ClientFailure) -> (responder: String, held: HeldRoster) {
    let id: String
    switch responderChoice {
    case .coordinator:
      guard let answer = try? await carrier.responder() else { throw .unreachable }
      switch answer {
      case .answer(let named): id = named.id
      case .refused(let problem): throw .refused(problem)
      }
    case .serving(_, let named):
      // Its hello would be addressed to the coordinator's own audience.
      guard named != SessionHandshake.audience else { throw .responderNotServing(named) }
      id = named
    }
    var checked = held
    if !holdsService(id, under: held) {
      checked = try await roster.refresh(through: carrier)
      guard holdsService(id, under: checked) else {
        switch responderChoice.service {
        case .coordinator: throw .responderNotRouting(id)
        case .model: throw .responderNotServing(id)
        }
      }
    }
    // The hint, and a refresh, can take as long as a call may: the roster may have gone past the bound meanwhile.
    guard roster.isFresh(at: now) else { throw .rosterStale }
    return (id, checked)
  }

  /// Whether `id` holds the service's permission in `held` now: an active, unexpired node with a live binding to a
  /// role that grants it.
  private func holdsService(_ id: String, under held: HeldRoster) -> Bool {
    GrantEvaluator(roster: held.head).holds(
      responderChoice.service.permission, by: id, evidence: .none, at: now) == .allowed
  }

  private func initiator(to responder: String, under held: HeldRoster) throws(ClientFailure)
    -> SessionInitiator
  {
    do {
      return try SessionInitiator(
        identity: identity, responder: responder, service: responderChoice.service, roster: held.head,
        highestEpochSeen: held.highestEpochSeen, clock: clock, signingClock: signingClock,
        monotonic: monotonic)
    } catch {
      throw .handshake(error)
    }
  }

  /// Sends the finish frame, which the responder answers with no frame; its refusal, if any.
  private func send(finish: Data) async throws(ClientFailure) -> CoordinatorProblem? {
    guard let answer = try? await carrier.exchange(finish) else { throw .unreachable }
    guard case .refused(let problem) = answer else { return nil }
    return problem
  }

  // MARK: Exchanging

  private func exchange(_ request: SessionRequest, in open: OpenSession) async -> Exchanged {
    let frame: Data
    switch seal(request, in: open) {
    case .success(let sealed): frame = sealed
    case .failure(.ended(let end)):
      return .ended(Self.end(end), .frame(.ended(end)), reopens: true, sent: false)
    case .failure(let error): return .unsealed(.frame(error))
    }
    let answer: CarrierAnswer<Data?>
    do {
      answer = try await carrier.exchange(frame)
    } catch {
      return .ended(.unreachable, .unreachable, reopens: false, sent: !RequestNotSent.caused(error))
    }
    switch answer {
    case .answer(let data?):
      switch open.session.openResult(data) {
      case .success(.response(let response)): return .response(response)
      case .success(.closed):
        return .ended(.peerClosed, .frame(.ended(.peerClosed)), reopens: true, sent: true)
      case .failure(let error): return .ended(.frameRejected, .frame(error), reopens: true, sent: true)
      }
    case .answer(nil):
      // A request answered with no frame: the two ends are out of step, and the request may have been carried out.
      return .ended(.unreachable, .unreachable, reopens: false, sent: true)
    case .refused(let problem) where problem.reason == ClientSessionEnd.sessionUnknown.rawValue:
      return .ended(.sessionUnknown, .refused(problem), reopens: true, sent: true)
    case .refused(let problem) where Self.isFrameRefusal(problem):
      return .ended(.frameRejected, .refused(problem), reopens: true, sent: true)
    case .refused(let problem):
      return .ended(.exchangeRefused, .refused(problem), reopens: false, sent: true)
    }
  }

  private func seal(_ request: SessionRequest, in open: OpenSession) -> Result<Data, SessionFrameError> {
    do {
      return .success(try open.session.seal(request))
    } catch {
      return .failure(error)
    }
  }

  /// The refusal `response` is, nil for a success. Its reason is checked as every refusal's is.
  private static func refusal(_ response: SessionResponse) -> CoordinatorProblem? {
    guard !(200..<300).contains(response.status) else { return nil }
    let reason = (try? JSONDecoder().decode(ProblemBody.self, from: response.body))?.reason
    return CoordinatorProblem(status: response.status, reason: reason ?? ProblemReason.unrecognized)
  }

  /// A refusal of the client's frame: `frame_refused`, `frame_rejected`, or a reason a frame is refused for.
  private static func isFrameRefusal(_ problem: CoordinatorProblem) -> Bool {
    problem.reason == FrameRejection.refusedBeforeOpening
      || problem.reason == ClientSessionEnd.frameRejected.rawValue
      || FrameRejection(rawValue: problem.reason) != nil
  }

  private static func end(_ end: SessionEnd) -> ClientSessionEnd {
    switch end {
    case .peerClosed: .peerClosed
    case .closed: .closed
    case .frameRejected: .frameRejected
    case .frameLimit: .frameLimit
    }
  }

  // MARK: Ending

  /// Whether, and how, a session's end sends `close`.
  private enum Closing {
    /// None is sent.
    case notSent
    /// Sent once, its answer not waited on for anything: at exit, when no hello follows.
    case sentOnce
    /// Sent before a new hello, and sent again when no answer comes back (``confirm(_:of:)``).
    case confirmed
  }

  /// Drops `session`, sending `close` first as `closing` says.
  private func end(_ session: OpenSession, _ reason: ClientSessionEnd, closing: Closing) async {
    current = nil
    if closing != .notSent, let close = session.session.close() {
      if closing == .confirmed {
        await confirm(close, of: session.session)
      } else {
        _ = try? await carrier.exchange(close)
      }
    }
    logger.info(
      "session_closed",
      metadata: [
        "session_id": "\(session.session.sessionID)", "responder": "\(session.session.responder)",
        "service": "\(responderChoice.service.rawValue)", "reason": "\(reason.rawValue)",
      ])
    onSessionEnded?(reason)
  }

  /// Sends `close` until the coordinator says the session ended, so it holds the session no longer as the next hello
  /// comes: a session it still held would count toward the identity's limit, and the hello could end another session
  /// of the identity to make room (docs/spec/session.md, "Roster changes"). Otherwise logs `session_close_unconfirmed`,
  /// and the client goes on all the same; a close cut short as its caller is canceled is not logged.
  private func confirm(_ close: Data, of session: InitiatorSession) async {
    guard await !isEnded(sending: close), !Task.isCancelled else { return }
    logger.warning(
      "session_close_unconfirmed",
      metadata: [
        "session_id": "\(session.sessionID)", "responder": "\(session.responder)",
        "service": "\(responderChoice.service.rawValue)",
      ])
  }

  /// Whether the coordinator said the session ended once `close` was sent, as ``isEnded(sending:through:retries:)``
  /// says, within ``closeDeadline``: past it, or once this task is canceled, the close is unconfirmed. The attempts
  /// are canceled then but not waited for, as a carrier may finish an exchange in flight only at its own limit
  /// (docs/spec/worker.md); they hold nothing of the client's, so what they come to later changes nothing.
  private func isEnded(sending close: Data) async -> Bool {
    let (carrier, retries, monotonic) = (carrier, closeRetries, monotonic)
    let outcome = CloseOutcome()
    let attempts = Task {
      outcome.settle(await Self.isEnded(sending: close, through: carrier, retries: retries))
    }
    let deadline = Task {
      try? await Self.sleep(on: monotonic, for: Self.closeDeadline)
      outcome.settle(false)
    }
    defer {
      attempts.cancel()
      deadline.cancel()
    }
    return await withTaskCancellationHandler {
      await outcome.value
    } onCancel: {
      outcome.settle(false)
    }
  }

  /// Whether the coordinator said the session ended once `close` was sent through `carrier`, the same bytes sent again
  /// at once when no answer came back, up to `retries` times, and never once the task is canceled. An answer with no
  /// frame, or with one, which only a session the coordinator ended as the close arrived is answered with, says so;
  /// so does `session_unknown`, as a copy is answered once the first ended the session. Any other refusal is an
  /// answer, so the close is not sent again, but says nothing of the session.
  private static func isEnded(
    sending close: Data, through carrier: any SessionCarrier, retries: Int64
  ) async -> Bool {
    var retried: Int64 = 0
    while !Task.isCancelled {
      switch try? await carrier.exchange(close) {
      case .answer?: return true
      case .refused(let problem)?: return problem.reason == ClientSessionEnd.sessionUnknown.rawValue
      case nil:
        guard retried < retries else { return false }
        retried += 1
      }
    }
    return false
  }

  private static func sleep<C: Clock<Duration>>(on clock: C, for duration: Duration) async throws {
    try await clock.sleep(for: duration)
  }

  // MARK: Turns

  private func takeTurn() async {
    guard isBusy else {
      isBusy = true
      return
    }
    await withCheckedContinuation { waiting.append($0) }
  }

  /// Hands the turn to the oldest call waiting, or frees it.
  private func passTurn() {
    guard !waiting.isEmpty else {
      isBusy = false
      return
    }
    waiting.removeFirst().resume()
  }

  // MARK: Support

  private var now: Int64 { wholeSeconds(clock.now()) }

  private func entry(of id: String, in held: HeldRoster) -> RosterIdentity? {
    held.head.document.identities.first { $0.id == id }
  }

  private func logOpened(_ session: InitiatorSession, under held: HeldRoster) {
    logger.info(
      "session_opened",
      metadata: [
        "session_id": "\(session.sessionID)", "responder": "\(session.responder)",
        "service": "\(responderChoice.service.rawValue)", "roster_version": "\(held.head.rosterVersion)",
        "epoch": "\(held.head.document.epoch)",
        "clock_offset_seconds": "\(session.clockOffset)",
        "clock_offset_bound_seconds": "\(session.clockOffsetBound)",
      ])
  }
}

/// The reason of a problem the coordinator answered inside the session.
private struct ProblemBody: Decodable {
  let reason: String
}

/// A session the client holds, as far as it may be shown.
public struct OpenedSession: Equatable, Sendable {
  /// The responder's roster id, checked under the client's roster.
  public let responder: String
  /// The service the session opened.
  public let service: ResponderService
  /// The responder's clock less this one's, as the handshake showed it, in whole seconds.
  public let clockOffsetSeconds: Int64
  /// How far either way the offset may be from ``clockOffsetSeconds``, in whole seconds, rounded up.
  public let clockOffsetBoundSeconds: Int64

  init(_ session: InitiatorSession, service: ResponderService) {
    responder = session.responder
    self.service = service
    clockOffsetSeconds = session.clockOffset
    clockOffsetBoundSeconds = session.clockOffsetBound
  }
}

extension InitiatorSession {
  fileprivate func openResult(_ frame: Data) -> Result<InitiatorEvent, SessionFrameError> {
    do {
      return .success(try open(frame))
    } catch {
      return .failure(error)
    }
  }
}

/// The first word on a `close`, from its attempts or its deadline; any later word is dropped.
private final class CloseOutcome: Sendable {
  private enum State {
    case waiting(CheckedContinuation<Bool, Never>?)
    case settled(Bool)
  }

  private let state = Mutex(State.waiting(nil))

  func settle(_ ended: Bool) {
    let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
      guard case .waiting(let waiter) = state else { return nil }
      state = .settled(ended)
      return waiter
    }
    waiter?.resume(returning: ended)
  }

  /// The first word, once it comes.
  var value: Bool {
    get async {
      await withCheckedContinuation { continuation in
        let settled: Bool? = state.withLock { state in
          switch state {
          case .settled(let ended): return ended
          case .waiting: state = .waiting(continuation)
          }
          return nil
        }
        if let settled { continuation.resume(returning: settled) }
      }
    }
  }
}

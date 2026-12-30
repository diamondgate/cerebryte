import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import Foundation
import Logging
import Synchronization

/// Why the coordinator ended a session: the `reason` of `session_closed` (docs/operations.md, "Sessions").
package enum SessionCloseReason: String, Sendable, CaseIterable {
  case peerClosed = "peer_closed"
  case idle
  case maximumAge = "max_age"
  case pendingExpired = "pending_expired"
  case rosterEntryChanged = "roster_entry_changed"
  case epochChanged = "epoch_changed"
  case frameRejected = "frame_rejected"
  case frameLimit = "frame_limit"
  /// The cryptographic library failed while sealing.
  case sealingFailed = "sealing_failed"
  case evicted
  case shutdown
  /// A clock reset applied to the coordinator's mark: every session ends in its quarantine.
  case clockReset = "clock_reset"
  /// The connection of a claim in flight closed, which withdrew the claim: its request has no response.
  case exchangeAbandoned = "exchange_abandoned"
  /// A routed session's responder may no longer serve though its roster entry is unchanged, as a binding or the
  /// responder itself expired.
  case responderNotServing = "responder_not_serving"
  /// A routed session's responder told the coordinator, in an `ended`, that it ended the session.
  case responderEnded = "responder_ended"
  /// For a routed session: no answer the coordinator could pass on came, within `link_exchange_seconds`, to a frame of
  /// it written on a link that stayed up.
  case answerLost = "answer_lost"
  /// For a routed session: the link a frame of it was written on closed, or was replaced, before its answer came. For
  /// a session the store answers over a link: the link closed with an exchange of it read and its answer not written.
  case linkClosed = "link_closed"
  /// For a session the store answers over a link: the link's listener told the store, in an `ended`, that it ended
  /// the session.
  case listenerEnded = "listener_ended"

  init(_ end: SessionEnd) {
    switch end {
    case .peerClosed: self = .peerClosed
    case .frameRejected: self = .frameRejected
    case .frameLimit: self = .frameLimit
    case .closed: self = .sealingFailed
    }
  }
}

/// Why the store refused a hello or a frame.
package enum SessionRefusal: Error, Equatable {
  /// The coordinator holds no roster yet.
  case rosterUnavailable
  /// As many sessions are held as the settings allow, or as many pending.
  case capacity
  /// The hello or the finish was refused.
  case handshake(SessionRejection)
  /// The frame names a session the coordinator does not hold.
  case unknown
  /// The frame was refused. Its session goes on, unless the frame opened and then broke the rules.
  case frame(FrameRejection)
  /// The hello's signer is over its handshake budget, for the seconds given.
  case rateLimited(retryAfterSeconds: Int64)
  /// As many checks of signatures nothing has authenticated run as the coordinator allows; the hello was not checked.
  case verificationBusy
  /// The hello came through a relay from an identity whose roster entry has no `client` mark.
  case relayNotAllowed
  /// A routed hello's responder holds the permission to serve but no link to the coordinator.
  case responderUnavailable
}

/// What a frame came to.
package enum FrameOutcome {
  /// The finish opened its session.
  case opened
  /// The peer's close ended its session.
  case closed
  /// A request, to answer through ``SessionStore/respond(_:to:fallback:)``.
  case request(SessionRequest, SessionExchange)
  /// The session ended as the frame arrived: the close to answer with.
  case ending(Data)
}

/// One of the store's own sessions, pending or open, that ended, for whatever carries it to tell the other side of its
/// link: never a routed session, whose ends are a ``RoutedEnd``.
package struct OwnEnd: Equatable, Sendable {
  package let sessionID: SessionID
  package let reason: SessionCloseReason
}

/// One request in flight in an open session.
package struct SessionExchange: Sendable {
  package let sessionID: SessionID
  /// The roster id of the session's peer: who the request is from.
  package let peer: String
  /// Whether the frame opened no later than the store's ``frameFreshness`` after its session's previous frame, either
  /// way, by the coordinator's monotonic clock: the peer sealed it after it opened that frame, so it was alive that
  /// recently (docs/spec/session.md, "Liveness").
  let recent: Bool
  /// The listener the session's hello arrived on, which each of its frames arrived on too.
  package let origin: RequestOrigin
  /// Called by whatever ends the session while the request is in flight.
  package let withdrawal: Withdrawal
  fileprivate let session: ResponderSession

  /// The peer, when the frame is evidence that it was alive recently: a recent frame of a session the direct listener
  /// took; nil otherwise. The one gate on that evidence (``RequestPrincipal/recentFrame``): no relayed session is
  /// evidence (docs/spec/session.md, "Liveness").
  package var livenessEvidence: String? { origin == .direct && recent ? peer : nil }
}

/// The withdrawal of a session's request in flight, which the session's end calls, whatever ends it: a request whose
/// session has ended can have no response, so one that can be withdrawn, as a claim can, should not run on.
package final class Withdrawal: Sendable {
  private let state = Mutex<(withdrawn: Bool, action: (@Sendable () -> Void)?)>((false, nil))

  /// Runs `action` once the request is withdrawn: at once if it already is.
  package func onWithdrawal(_ action: @escaping @Sendable () -> Void) {
    let withdrawn = state.withLock { state -> Bool in
      if !state.withdrawn { state.action = action }
      return state.withdrawn
    }
    if withdrawn { action() }
  }

  /// Withdraws the request; only the first call runs the action.
  func withdraw() {
    let action = state.withLock { state -> (@Sendable () -> Void)? in
      defer { state = (true, nil) }
      return state.withdrawn ? nil : state.action
    }
    action?()
  }
}

/// The coordinator's pending and open sessions, held in memory only, so a restart ends them all
/// (docs/spec/session.md, "Ending"), and the routed sessions it carries for other responders (SessionStore+Routed.swift).
/// It refuses a hello beyond its limits, ends a session that was idle too long, is too old, or whose peer's roster entry
/// or the roster's epoch changed since its hello, and logs each session it opens, refuses and ends. It never logs a key,
/// a frame's plaintext or a fingerprint word.
package final class SessionStore: Sendable {
  let settings: SessionSettings
  /// The limits on the routed sessions the store carries.
  let linkSettings: LinkSettings
  private let service: ResponderService
  let clock: any VerifyingClock
  /// The coordinator's monotonic clock, which times each session's frames for liveness.
  package let elapsed: @Sendable () -> Duration
  /// What accepts are issued at: the coordinator's clock as it reads, not the guarded time it judges by.
  private let signingClock: any SigningClock
  /// The roster requests are checked against now.
  let roster: @Sendable () -> RosterHolder.Trust?
  /// The window within which a frame counts as recent evidence of its peer's liveness: the longest a frame may open
  /// after its session's previous frame.
  let frameFreshness: Duration
  /// Where hellos are recorded against replay: the queue's, which survives a restart.
  let replayStore: any ReplayStore
  let logger: Logger
  package let metrics: MetricRegistry
  let alerts: AlertSink
  let state = Mutex(State())
  private let alarms: Mutex<SessionAlarms>
  /// Each identity's budgets; nil when nothing limits them.
  package let rateLimits: RateLimits?
  /// The cap on the checks of hellos, shared with the other checks of signatures nothing has authenticated yet; nil
  /// when nothing caps them.
  let verifications: VerificationSlots?
  private let interleaving: Interleaving
  /// Where the ends of routed sessions go, each to be told its link.
  let routedEnded: @Sendable ([RoutedEnd]) -> Void
  /// Whether a routed responder holds a link to the coordinator now.
  let holdsLink: @Sendable (_ responder: String) -> Bool
  /// Where the ends of the store's own sessions go, each to be told to the link it is answered over.
  let ownEnded: @Sendable ([OwnEnd]) -> Void

  /// Points where a test runs something of its own, to fix the order of what would otherwise race. Each runs outside
  /// the store's lock; nothing outside the tests sets one.
  package struct Interleaving: Sendable {
    /// After a hello verified, before the store holds it.
    var afterHelloChecked: @Sendable () -> Void = {}
    /// After a finish opened its session in the library, before the store holds it as open.
    var afterFinishOpened: @Sendable () -> Void = {}
    /// After a finish was refused in the library, before the store lets its pending session go.
    var afterFinishRefused: @Sendable () -> Void = {}
    /// After a frame of an open session opened as a request, before the store holds the request as in flight.
    var beforeRequestHeld: @Sendable () -> Void = {}
    /// After a response was sealed, before the store records it as sent.
    var afterResponseSealed: @Sendable () -> Void = {}
  }

  /// - Parameters:
  ///   - frameFreshness: the window within which a frame counts as recent evidence of liveness; every caller states it.
  ///   - service: the service whose hellos the store answers, which sets their audience: the coordinator's own, or a
  ///     routed service's, whose audience is the roster id of the identity each hello is answered as.
  ///   - linkSettings: the limits on the routed sessions the store carries.
  ///   - routedEnded: called, outside the store's lock, with every routed session that ended, to tell its link.
  ///   - holdsLink: whether a routed responder holds a link now; read outside the store's lock.
  ///   - ownEnded: called, outside the store's lock, with every one of the store's own sessions that ended,
  ///     pending or open, as it ended, before the call that ended it returns: a session a frame ends is told before
  ///     that frame is answered. A pending session whose finish is refused is the one not told: whatever holds it
  ///     learns of that end from ``holds(_:)``, once the finish is answered.
  package init(
    settings: SessionSettings, clock: any VerifyingClock, signingClock: any SigningClock,
    roster: @escaping @Sendable () -> RosterHolder.Trust?,
    replayStore: any ReplayStore, metrics: MetricRegistry, alerts: AlertSink, logger: Logger,
    frameFreshness: Duration, service: ResponderService = .coordinator,
    linkSettings: LinkSettings = LinkSettings(),
    rateLimits: RateLimits? = nil, verifications: VerificationSlots? = nil,
    elapsed: (@Sendable () -> Duration)? = nil, interleaving: Interleaving = Interleaving(),
    routedEnded: @escaping @Sendable ([RoutedEnd]) -> Void = { _ in },
    holdsLink: @escaping @Sendable (_ responder: String) -> Bool = { _ in true },
    ownEnded: @escaping @Sendable ([OwnEnd]) -> Void = { _ in }
  ) {
    self.holdsLink = holdsLink
    self.ownEnded = ownEnded
    self.service = service
    self.settings = settings
    self.linkSettings = linkSettings
    self.routedEnded = routedEnded
    self.clock = clock
    let start = ContinuousClock.now
    self.elapsed = elapsed ?? { start.duration(to: .now) }
    self.signingClock = signingClock
    self.roster = roster
    self.frameFreshness = frameFreshness
    self.replayStore = replayStore
    self.logger = logger
    self.metrics = metrics
    self.alerts = alerts
    self.rateLimits = rateLimits
    self.verifications = verifications
    self.interleaving = interleaving
    alarms = Mutex(SessionAlarms(settings))
  }

  /// The sessions open now, pending ones not counted.
  var activeCount: Int { state.withLock { $0.open.count } }

  /// The initiator as the roster listed it when its hello was checked.
  struct Peer {
    let id: String
    let entry: RosterIdentity?
    let epoch: UInt64
    let rosterVersion: UInt64
  }

  struct Pending {
    let pending: PendingSession
    let peer: Peer
    /// The listener its hello arrived on: only a frame from there finds it.
    let origin: RequestOrigin
    let acceptedAt: Int64
    let started: ContinuousClock.Instant
    /// The monotonic clock before its accept was made.
    let accepting: Duration
    /// Where it comes among the pending sessions the store has held: what orders them for eviction, which whole seconds
    /// of the coordinator's clock cannot.
    let admission: UInt64
    /// Whether a refusal of a copy of its hello has been logged.
    var refusalLogged = false
  }

  struct Open {
    let session: ResponderSession
    let peer: Peer
    /// The listener its hello arrived on: only a frame from there finds it.
    let origin: RequestOrigin
    let openedAt: Int64
    var lastFrameAt: Int64
    /// The monotonic clock as its last frame either way opened, or before it was sealed; before its accept was made
    /// until a request opens. Each request was sealed after this, as its peer seals one only once it has opened the
    /// frame before, or the accept.
    var lastFrameElapsed: Duration
    var framesIn = 0
    var framesOut = 0
    var refusalLogged = false
    /// The request in flight, from its frame until its response is sealed: while there is one, the session is not
    /// idle, a hello at its peer's limit ends it only after the peer's sessions with none, and its end withdraws it.
    var inFlight: Withdrawal?
  }

  struct State {
    var pending: [SessionID: Pending] = [:]
    var open: [SessionID: Open] = [:]
    /// The routed sessions, pending and open, which count with the others toward every limit.
    var routed: [SessionID: Routed] = [:]
    /// The pending sessions held so far, which numbers the next one's admission.
    var admissions: UInt64 = 0
    /// The frames of routed sessions taken so far, which numbers the next one's ticket.
    var routedTickets: UInt64 = 0

    /// Each session `peer` holds, with where it comes in the order a hello at its limit ends them in.
    func held(by peer: String) -> [(id: SessionID, rank: EvictionRank)] {
      pending.filter { $0.value.peer.id == peer }.map { ($0.key, .pending(admission: $0.value.admission)) }
        + open.filter { $0.value.peer.id == peer }.map {
          let last = $0.value.lastFrameAt
          return ($0.key, $0.value.inFlight == nil ? .open(lastFrameAt: last) : .answering(lastFrameAt: last))
        }
        + routed.filter { $0.value.peer.id == peer }.map { ($0.key, $0.value.rank) }
    }

    /// Whether any session, pending, open or routed, is held as `id`.
    func holds(_ id: SessionID) -> Bool { pending[id] != nil || open[id] != nil || routed[id] != nil }

    /// Whether `id` is held pending, a routed session included until its finish opened it.
    func isPending(_ id: SessionID) -> Bool { pending[id] != nil || routed[id].map { !$0.isOpen } ?? false }

    /// The pending sessions held, routed ones included.
    var pendingCount: Int { pending.count + routed.values.count { !$0.isOpen } }

    /// Every session held.
    var count: Int { pending.count + open.count + routed.count }

    /// The open routed sessions.
    var routedOpenCount: Int { routed.values.count(where: \.isOpen) }
  }

  /// Which of an identity's sessions a hello at its limit ends first: in the order of the cases, and within one, of
  /// what it carries.
  enum EvictionRank: Comparable {
    /// Pending, oldest admission first.
    case pending(admission: UInt64)
    /// Open, with no request in flight, oldest last frame first.
    case open(lastFrameAt: Int64)
    /// Open, with a request being answered, oldest last frame first.
    case answering(lastFrameAt: Int64)
  }

  /// A session ended, for its `session_closed` line.
  struct Ended {
    let id: SessionID
    let peer: String
    let reason: SessionCloseReason
    let framesIn: Int
    let framesOut: Int
    let since: Int64
    /// The request the session had in flight as it ended.
    let inFlight: Withdrawal?
    /// Whether it ended pending, before a finish opened it.
    let wasPending: Bool
    /// What its link is to be told: for a routed session alone.
    let routedEnd: RoutedEnd?
    /// The reason a routed session's responder gave in the `ended` that ended it, as it gave it.
    var responderReason: String?
    /// The reason the listener of the link the session is answered over gave in the `ended` that ended it, as it gave
    /// it.
    var listenerReason: String?

    init(_ id: SessionID, _ pending: Pending, _ reason: SessionCloseReason) {
      self.id = id
      wasPending = true
      peer = pending.peer.id
      self.reason = reason
      framesIn = 0
      framesOut = 0
      since = pending.acceptedAt
      inFlight = nil
      routedEnd = nil
    }

    init(_ id: SessionID, _ open: Open, _ reason: SessionCloseReason, closeSent: Bool = false) {
      self.id = id
      peer = open.peer.id
      self.reason = reason
      framesIn = open.framesIn
      framesOut = open.framesOut + (closeSent ? 1 : 0)
      since = open.openedAt
      inFlight = open.inFlight
      wasPending = false
      routedEnd = nil
    }

    init(_ id: SessionID, _ routed: Routed, _ reason: SessionCloseReason) {
      self.id = id
      peer = routed.peer.id
      self.reason = reason
      framesIn = Int(routed.toResponder)
      framesOut = Int(routed.toInitiator)
      since = routed.openedAt ?? routed.heldAt
      inFlight = nil
      wasPending = !routed.isOpen
      routedEnd = RoutedEnd(
        sessionID: id, responder: routed.responder, requestID: routed.requestID,
        reason: routed.requestID.flatMap { _ in reason.routedEnd },
        tickets: (routed.inFlight.map { [$0.ticket] } ?? []) + routed.closes.sorted())
    }

    /// Its `session_closed` line's metadata, its age as of `now`.
    func metadata(at now: Int64) -> Logger.Metadata {
      var metadata: Logger.Metadata = [
        "session_id": "\(id)", "peer": "\(peer)", "reason": "\(reason.rawValue)", "frames_in": "\(framesIn)",
        "frames_out": "\(framesOut)", "age_seconds": "\(now - since)",
      ]
      if let responderReason { metadata["responder_reason"] = "\(responderReason)" }
      if let listenerReason { metadata["listener_reason"] = "\(listenerReason)" }
      return metadata
    }

    /// What the store's `ownEnded` is told of it: nil for a routed session.
    var ownEnd: OwnEnd? { routedEnd == nil ? OwnEnd(sessionID: id, reason: reason) : nil }
  }

  var now: Int64 { wholeSeconds(clock.now()) }

  // MARK: Handshake

  /// Checks `hello` as `identity` under the current roster and holds the session pending, answering the accept. At
  /// the hello's signer's own limit, its oldest pending session, or with none its longest-idle session with no request
  /// in flight, or its longest-idle one when each has a request in flight, is ended to make room, but only for a hello
  /// that is then held: one refused at the total or pending limit ends nothing. The hello is charged to its signer's
  /// handshake budget only once it verified, was recorded against replay and is within the total and pending limits,
  /// so neither a copy nor a hello refused for capacity is charged; over the budget it is refused, and nothing is held
  /// or ended for it. Its check takes one of the coordinator's verifications; with none free it is refused unchecked,
  /// and nothing is recorded. The session is held as `origin`'s, the listener the hello arrived on: a frame from any
  /// other finds no session. The signer's limit counts its sessions of every origin. A hello through a relay is refused
  /// once charged unless its signer's roster entry is marked `client`, and nothing is held or ended for it.
  package func open(
    _ hello: Data, as identity: SessionIdentity, from origin: RequestOrigin
  ) throws(SessionRefusal) -> Data {
    try openSession(hello, as: identity, from: origin).accept
  }

  /// ``open(_:as:from:)``, answering with the accept the id of the session held for it.
  package func openSession(
    _ hello: Data, as identity: SessionIdentity, from origin: RequestOrigin
  ) throws(SessionRefusal) -> (id: SessionID, accept: Data) {
    let started = ContinuousClock.now
    // Before the accept is made, so its first request, sealed after the accept opened, comes no sooner after this.
    let accepting = elapsed()
    guard let trust = roster() else {
      refused("roster_unavailable", afterSignature: false)
      countHandshake(.refused)
      throw .rosterUnavailable
    }
    let responder = SessionResponder(
      identity: identity, service: service, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen,
      clock: clock, signingClock: signingClock, replayStore: replayStore,
      maximumAgeSeconds: settings.maximumAgeSeconds)
    let check = { () throws(SessionRejection) -> PendingSession in try responder.accept(hello) }
    let checked: PendingSession?
    do throws(SessionRejection) {
      if let verifications {
        checked = try verifications.run(.openSession, check)
      } else {
        checked = try check()
      }
    } catch {
      refusedHello(error, hello)
      throw .handshake(error)
    }
    guard let pending = checked else {
      countHandshake(.refused)
      throw .verificationBusy
    }
    let document = trust.roster.document
    let peer = Peer(
      id: pending.initiator, entry: document.identities.first { $0.id == pending.initiator },
      epoch: document.epoch, rosterVersion: trust.roster.rosterVersion)
    interleaving.afterHelloChecked()
    let now = self.now
    // The roster held now, which may have moved on since the hello was checked.
    let current = roster()
    let (admission, ended) = state.withLock { state -> (Admission, [Ended]) in
      var ended = sweep(&state, at: now, under: current)
      // A session id names one hello, which replay protection lets through once; this never overwrites a session.
      guard !state.holds(pending.sessionID) else { return (.duplicate, ended) }
      let evicting = evictions(in: state, toHoldOneMoreOf: peer.id)
      if let full = fullLimit(of: state, evicting: evicting) { return (.full(full), ended) }
      if let refusal = rateLimits?.spend(.handshake, by: peer.id) { return (.overBudget(refusal), ended) }
      if origin == .relay, !(peer.entry?.relay ?? []).contains(.client) { return (.relayNotAllowed, ended) }
      ended += evict(evicting, from: &state)
      state.admissions += 1
      state.pending[pending.sessionID] = Pending(
        pending: pending, peer: peer, origin: origin, acceptedAt: now, started: started, accepting: accepting,
        admission: state.admissions)
      return (.held, ended)
    }
    log(ended)
    if let refusal = refusal(of: admission, sessionID: pending.sessionID, peer: peer.id) { throw refusal }
    return (pending.sessionID, pending.accept)
  }

  /// What came of a hello the store had checked and recorded.
  enum Admission {
    case held
    case full(SessionSettings.Setting)
    case overBudget(RateLimits.Refusal)
    case duplicate
    case relayNotAllowed
    /// A routed hello whose responder does not hold a routed service's serving permission.
    case responderNotServing
    /// A routed hello whose responder holds the permission but no link.
    case responderUnavailable
    /// A routed hello that the roster held as it was to be held would end at once, for this reason.
    case stale(SessionCloseReason)
  }

  /// The limit a hello would take the store past, with `evicting` ended to make room for it; nil when it is within
  /// both. The evictions are made only if the hello is then held.
  func fullLimit(of state: State, evicting: [SessionID]) -> SessionSettings.Setting? {
    let pendingEvicted = evicting.count(where: state.isPending)
    if state.pendingCount - pendingEvicted >= Int(settings.pending) { return SessionSettings.pendingLimit }
    if state.count - evicting.count >= Int(settings.total) { return SessionSettings.totalLimit }
    return nil
  }

  /// Logs and counts a hello `peer` signed that came to `admission`, and answers the refusal to throw for it; nil for a
  /// hello held.
  func refusal(of admission: Admission, sessionID: SessionID, peer: String) -> SessionRefusal? {
    switch admission {
    case .held:
      alarms.withLock { $0.held() }
      return nil
    case .full(let limit):
      refusedForCapacity(limit, peer: peer)
      return .capacity
    case .overBudget(let refusal):
      rateLimits?.report(refusal)
      countHandshake(.refused)
      return .rateLimited(retryAfterSeconds: refusal.wait)
    case .duplicate:
      let rejection = SessionRejection.object(.replayed)
      logRefusal(afterSignaturesOf: sessionID, rejection.reason, peer: peer)
      counted(rejection)
      return .handshake(rejection)
    case .relayNotAllowed:
      // Logged every time, as for capacity: the hello was recorded against replay and charged.
      refused(Reason.relayNotAllowed.rawValue, peer: peer, afterSignature: true)
      counted(Reason.relayNotAllowed.rawValue)
      return .relayNotAllowed
    case .responderNotServing:
      // Logged every time, as for relay_not_allowed: the hello was recorded against replay and charged.
      let rejection = SessionRejection.responderNotServing
      refused(rejection.reason, peer: peer, afterSignature: true)
      counted(rejection)
      return .handshake(rejection)
    case .responderUnavailable:
      refused(Reason.responderUnavailable.rawValue, peer: peer, afterSignature: true)
      counted(Reason.responderUnavailable.rawValue)
      return .responderUnavailable
    case .stale(let reason):
      let refusal = Self.refusal(ofStale: reason)
      switch refusal {
      case .handshake(let rejection):
        refused(rejection.reason, peer: peer, afterSignature: true)
        counted(rejection)
      default:
        refused(Reason.responderUnavailable.rawValue, peer: peer, afterSignature: true)
        counted(Reason.responderUnavailable.rawValue)
      }
      return refusal
    }
  }

  /// How a routed hello is refused that the roster held as it was to be held would end at once for `reason`: one
  /// signed under an epoch the roster has left is `stale_epoch`, as checked again it would be, so its initiator
  /// catches up and signs another; one whose responder may no longer serve is `responder_not_serving`; and one whose
  /// initiator's or responder's roster entry changed meanwhile is `responder_unavailable`, to be sent again as a new
  /// hello, which is checked under the new roster.
  private static func refusal(ofStale reason: SessionCloseReason) -> SessionRefusal {
    switch reason {
    case .epochChanged: .handshake(.object(.staleEpoch))
    case .responderNotServing: .handshake(.responderNotServing)
    default: .responderUnavailable
    }
  }

  /// The sessions of `peer` to end so that it holds fewer than its limit: its pending ones first, in the order they
  /// were held, then its longest-idle open ones, oldest last frame first, those with no request in flight before any
  /// with one. A pending session carries no request, so ending it costs its client at most a handshake made again
  /// (docs/spec/session.md, "Roster changes"). A session whose request is being answered, as a claim waiting for work,
  /// is ended only once every other session of `peer` has one too, and then still ended, so `peer`'s own requests
  /// never lock it out. The session id settles a tie between open sessions, so the choice never depends on dictionary
  /// order.
  func evictions(in state: State, toHoldOneMoreOf peer: String) -> [SessionID] {
    let held = state.held(by: peer).sorted { ($0.rank, $0.id.description) < ($1.rank, $1.id.description) }
    let excess = held.count - Int(settings.perIdentity) + 1
    return excess > 0 ? held.prefix(excess).map(\.id) : []
  }

  func evict(_ ids: [SessionID], from state: inout State) -> [Ended] {
    var ended: [Ended] = []
    for id in ids {
      if let pending = state.pending.removeValue(forKey: id) { ended.append(Ended(id, pending, .evicted)) }
      if let open = state.open.removeValue(forKey: id) { ended.append(Ended(id, open, .evicted)) }
      if let routed = state.routed.removeValue(forKey: id) { ended.append(Ended(id, routed, .evicted)) }
    }
    return ended
  }

  // MARK: Frames

  /// Takes one frame from `origin`: the finish of a pending session, or a frame of an open one. A session that has to
  /// end as the frame arrives is ended first, and answered with a close when it is open. A frame naming a session held
  /// for another origin is answered as one naming none: it ends, sweeps and marks nothing.
  package func receive(_ frame: Data, from origin: RequestOrigin) throws(SessionRefusal) -> FrameOutcome {
    let id = try sessionID(of: frame)
    let now = self.now
    let trust = roster()
    enum Found {
      case none
      case pending(Pending)
      case open(Open, ending: SessionCloseReason?)
    }
    let (found, ended) = state.withLock { state -> (Found, [Ended]) in
      if let pending = state.pending[id] {
        guard pending.origin == origin else { return (.none, []) }
        if let reason = closure(of: pending, at: now, under: trust) {
          state.pending[id] = nil
          return (.none, [Ended(id, pending, reason)])
        }
        return (.pending(pending), [])
      }
      guard let open = state.open[id], open.origin == origin else { return (.none, []) }
      if let reason = closure(of: open, at: now, under: trust) {
        state.open[id] = nil
        return (.open(open, ending: reason), [])
      }
      return (.open(open, ending: nil), [])
    }
    log(ended)
    switch found {
    case .none:
      countUnknown()
      throw .unknown
    case .pending(let pending):
      return try finish(id, pending, with: frame, at: now)
    case .open(let open, let reason?):
      let close = open.session.close()
      log([Ended(id, open, reason, closeSent: close != nil)])
      guard let close else { throw .unknown }
      return .ending(close)
    case .open(let open, nil):
      return try take(frame, for: id, in: open, at: now)
    }
  }

  /// Refuses a frame from `origin`, from its header alone, unless it names a session held for that origin, routed ones
  /// included: what a transport asks before reading the rest, so a frame of no session costs only its header.
  package func screen(_ header: Data, from origin: RequestOrigin) throws(SessionRefusal) {
    let id = try sessionID(of: header)
    guard
      state.withLock({ ($0.pending[id]?.origin ?? $0.open[id]?.origin ?? $0.routed[id]?.origin) == origin })
    else {
      countUnknown()
      throw .unknown
    }
  }

  private func sessionID(of frame: Data) throws(SessionRefusal) -> SessionID {
    guard let id = Frame.sessionID(of: frame) else {
      countEnvelopeReject(FrameRejection.malformed.rawValue)
      throw .frame(.malformed)
    }
    return id
  }

  /// A frame of no session held: `envelope_rejects_total{reason="session_unknown"}`.
  func countUnknown() {
    countEnvelopeReject(Reason.sessionUnknown.rawValue)
  }

  private func finish(
    _ id: SessionID, _ pending: Pending, with frame: Data, at now: Int64
  ) throws(SessionRefusal) -> FrameOutcome {
    let session: ResponderSession
    do {
      session = try pending.pending.finish(frame)
    } catch {
      interleaving.afterFinishRefused()
      // The pending session may have ended while its finish was checked, and was counted unfinished as it did: the
      // hello is counted refused only if this finish is what ends it, so it is counted once.
      let ended = state.withLock { $0.pending.removeValue(forKey: id) != nil }
      rejected(error, peer: pending.peer.id, countingHandshake: ended)
      throw .handshake(error)
    }
    interleaving.afterFinishOpened()
    // The pending session may have ended while its finish was checked (evicted, swept, or every session closed):
    // only one still held becomes open. It keeps what was marked on it meanwhile, as a copy of its hello logged.
    let opened = state.withLock { state -> Bool in
      guard let removed = state.pending.removeValue(forKey: id) else { return false }
      state.open[id] = Open(
        session: session, peer: pending.peer, origin: pending.origin, openedAt: now, lastFrameAt: now,
        lastFrameElapsed: pending.accepting, framesIn: 1, refusalLogged: removed.refusalLogged)
      return true
    }
    guard opened else {
      countUnknown()
      throw .unknown
    }
    let elapsed = ContinuousClock.now - pending.started
    countHandshake(.opened)
    metrics.observe(MetricCatalog.handshakeSeconds, seconds: seconds(elapsed))
    publishActive()
    logger.info(
      "session_opened",
      metadata: [
        "session_id": "\(id)", "peer": "\(pending.peer.id)",
        "kind": "\(pending.peer.entry?.kind.rawValue ?? "unknown")",
        "roster_version": "\(pending.peer.rosterVersion)", "handshake_ms": "\(milliseconds(elapsed))",
      ])
    return .opened
  }

  /// Whether a frame that opened at `opened` is recent after its session's previous frame at `previous`, both by the
  /// monotonic clock, within `freshness`, and the session's last frame time after it. A frame opened before `previous` was recorded, as a
  /// request whose close, on another connection, opened after it but took the lock first, is not recent, and leaves
  /// the time as it was: the session's frame time never moves backward.
  static func frameTiming(openedAt opened: Duration, after previous: Duration, within freshness: Duration)
    -> (
      recent: Bool, last: Duration
    )
  {
    (opened >= previous && opened - previous <= freshness, max(previous, opened))
  }

  /// Opens a frame of an open session. Only a frame that opened is the session's activity: one refused before it opened
  /// changes nothing, so it neither holds an idle session open nor counts among `frames_in`.
  private func take(
    _ frame: Data, for id: SessionID, in open: Open, at now: Int64
  ) throws(SessionRefusal) -> FrameOutcome {
    do {
      let event = try open.session.open(frame)
      let opened = elapsed()
      if case .request = event { interleaving.beforeRequestHeld() }
      let withdrawal = Withdrawal()
      let (held, recent) = state.withLock { state -> (Bool, Bool) in
        guard let previous = state.open[id]?.lastFrameElapsed else { return (false, false) }
        let timing = Self.frameTiming(openedAt: opened, after: previous, within: frameFreshness)
        state.open[id]?.lastFrameAt = now
        state.open[id]?.lastFrameElapsed = timing.last
        state.open[id]?.framesIn += 1
        if case .request = event { state.open[id]?.inFlight = withdrawal }
        return (true, timing.recent)
      }
      switch event {
      case .closed:
        end(id, open, .peerClosed)
        return .closed
      case .request(let request):
        // A session ended since its frame was found has nothing in flight to withdraw later: withdrawn now.
        if !held { withdrawal.withdraw() }
        return .request(
          request,
          SessionExchange(
            sessionID: id, peer: open.peer.id, recent: recent, origin: open.origin, withdrawal: withdrawal,
            session: open.session))
      }
    } catch {
      switch error {
      case .rejected(let rejection):
        // Both the reason and the channel's own end must say the frame opened: the end is read after the channel's
        // lock is released, so a frame refused before it opened may see the end a peer's frame that opened and broke
        // the rules set meanwhile, and a close sealed meanwhile ends the channel as `closed`.
        if rejection.followsOpening && open.session.end == .frameRejected {
          end(id, open, .frameRejected)
          frameRejectedAfterOpening(rejection, in: id, of: open.peer.id)
        } else {
          frameRejectedBeforeOpening(rejection, in: id, of: open.peer.id)
        }
        throw .frame(rejection)
      case .ended(let reason):
        end(id, open, SessionCloseReason(reason))
      case .outOfTurn, .messageTooLarge, .invalidMessage:
        // Only sealing refuses these; opening a frame does not.
        end(id, open, .frameRejected)
      }
      throw .unknown
    }
  }

  /// Ends the session of a request withdrawn as its connection closed, which is left with no response: the peer
  /// opens a new session.
  package func abandon(_ exchange: SessionExchange) {
    let held = state.withLock { state -> Open? in state.open.removeValue(forKey: exchange.sessionID) }
    log(held.map { [Ended(exchange.sessionID, $0, .exchangeAbandoned)] } ?? [])
  }

  /// Seals `response` to the request in flight; `fallback` instead when `response` does not fit a frame or breaks
  /// the message rules. A session ended meanwhile is answered `session_unknown`.
  package func respond(
    _ response: SessionResponse, to exchange: SessionExchange, fallback: SessionResponse
  ) throws(SessionRefusal) -> Data {
    let frame: Data
    // Before the response is sealed, so the peer's next request, sealed after it opened this one, comes no sooner after.
    let sealing = elapsed()
    do {
      frame = try Self.seal(response, or: fallback, in: exchange.session)
    } catch {
      let ended = state.withLock { state -> Ended? in
        state.open.removeValue(forKey: exchange.sessionID).map {
          Ended(exchange.sessionID, $0, Self.reason(error))
        }
      }
      log(ended.map { [$0] } ?? [])
      throw .unknown
    }
    interleaving.afterResponseSealed()
    let now = self.now
    // The session may have ended while its request was answered, by that very request when it carried a roster that
    // changes its peer's entry: nothing more is sent in a session that has ended.
    let held = state.withLock { state -> Bool in
      guard let previous = state.open[exchange.sessionID]?.lastFrameElapsed else { return false }
      // A peer that sealed its next request without opening this response can have it taken once this response was
      // sealed, before this lock: its opening stays the frame time, which never moves backward, and its mark stays.
      state.open[exchange.sessionID]?.lastFrameAt = now
      state.open[exchange.sessionID]?.lastFrameElapsed = max(previous, sealing)
      state.open[exchange.sessionID]?.framesOut += 1
      if state.open[exchange.sessionID]?.inFlight === exchange.withdrawal {
        state.open[exchange.sessionID]?.inFlight = nil
      }
      return true
    }
    guard held else {
      countUnknown()
      throw .unknown
    }
    return frame
  }

  private static func seal(
    _ response: SessionResponse, or fallback: SessionResponse, in session: ResponderSession
  ) throws(SessionFrameError) -> Data {
    do throws(SessionFrameError) {
      return try session.seal(response)
    } catch .messageTooLarge, .invalidMessage {
      return try session.seal(fallback)
    }
  }

  /// Why a session that refused to seal has ended.
  private static func reason(_ error: SessionFrameError) -> SessionCloseReason {
    guard case .ended(let end) = error else { return .frameRejected }
    return SessionCloseReason(end)
  }

  /// Ends session `id`, pending or open, for `reason`, as whatever carries the store's sessions over a link has to:
  /// `link_closed` when the link closed with an exchange of it unanswered, or `listener_ended` when the link's listener
  /// ended it, with the reason the listener gave as `listenerReason`. A routed session is not ended here. A session no
  /// longer held is no matter: answers whether one ended.
  @discardableResult
  package func end(_ id: SessionID, _ reason: SessionCloseReason, listenerReason: String? = nil) -> Bool {
    let held = state.withLock { state -> Ended? in
      if let pending = state.pending.removeValue(forKey: id) { return Ended(id, pending, reason) }
      return state.open.removeValue(forKey: id).map { Ended(id, $0, reason) }
    }
    guard var ended = held else { return false }
    ended.listenerReason = listenerReason
    log([ended])
    return true
  }

  /// Whether session `id` is held, pending or open; a routed session is not counted.
  package func holds(_ id: SessionID) -> Bool {
    state.withLock { $0.pending[id] != nil || $0.open[id] != nil }
  }

  /// Ends a session still held. One no longer held was ended, and logged, by whatever removed it.
  private func end(_ id: SessionID, _ open: Open, _ reason: SessionCloseReason) {
    let held = state.withLock { state -> Open? in state.open.removeValue(forKey: id) }
    log(held.map { [Ended(id, $0, reason)] } ?? [])
  }

  // MARK: Closure

  /// Ends every session that has to end now: a pending one past its wait, an open one idle too long or too old, and
  /// either whose peer's roster entry or the roster's epoch changed since its hello. Run on an interval and after
  /// each roster adoption, so the sessions held are only those that may go on.
  package func sweep() {
    let now = self.now
    let trust = roster()
    log(state.withLock { sweep(&$0, at: now, under: trust) })
    publishActive()
  }

  /// Ends every session, as the coordinator stops.
  package func closeAll(_ reason: SessionCloseReason) {
    let ended = state.withLock { state -> [Ended] in
      let ended =
        state.pending.map { Ended($0.key, $0.value, reason) }
        + state.open.map { Ended($0.key, $0.value, reason) }
        + state.routed.map { Ended($0.key, $0.value, reason) }
      // Tickets keep counting up, so a waiter on a frame taken before never shares one with a frame taken after.
      let tickets = state.routedTickets
      state = State()
      state.routedTickets = tickets
      return ended
    }
    log(ended)
  }

  func sweep(_ state: inout State, at now: Int64, under trust: RosterHolder.Trust?) -> [Ended] {
    var ended: [Ended] = []
    for (id, pending) in state.pending {
      guard let reason = closure(of: pending, at: now, under: trust) else { continue }
      state.pending[id] = nil
      ended.append(Ended(id, pending, reason))
    }
    for (id, open) in state.open {
      guard let reason = closure(of: open, at: now, under: trust) else { continue }
      state.open[id] = nil
      ended.append(Ended(id, open, reason))
    }
    for (id, routed) in state.routed {
      guard let reason = closure(of: routed, at: now, under: trust) else { continue }
      state.routed[id] = nil
      ended.append(Ended(id, routed, reason))
    }
    return ended
  }

  private func closure(of pending: Pending, at now: Int64, under trust: RosterHolder.Trust?)
    -> SessionCloseReason?
  {
    if now - pending.acceptedAt > settings.pendingSeconds { return .pendingExpired }
    return closure(of: pending.peer, under: trust)
  }

  private func closure(of open: Open, at now: Int64, under trust: RosterHolder.Trust?) -> SessionCloseReason?
  {
    if open.inFlight == nil, now - open.lastFrameAt > settings.idleSeconds { return .idle }
    if now - open.openedAt > settings.maximumAgeSeconds { return .maximumAge }
    return closure(of: open.peer, under: trust)
  }

  /// Any change to the peer's entry ends its session, as does a new epoch; the grants of each request it carries are
  /// still evaluated under the current roster.
  func closure(of peer: Peer, under trust: RosterHolder.Trust?) -> SessionCloseReason? {
    let document = trust?.roster.document
    guard document?.identities.first(where: { $0.id == peer.id }) == peer.entry else {
      return .rosterEntryChanged
    }
    guard document?.epoch == peer.epoch else { return .epochChanged }
    return nil
  }

  // MARK: Log

  /// A hello that failed its checks: refused, counted, and raised as its alerts say. One refused after its signatures
  /// verified can be sent again by anyone who saw it, to be refused again, so it is logged as
  /// ``logRefusal(afterSignaturesOf:_:peer:)`` says, under the signer its header names: authentic, as the
  /// signatures over that header verified.
  func refusedHello(_ rejection: SessionRejection, _ hello: Data) {
    if rejection.followsSignatures, let object = try? SignedObject(parsing: hello) {
      let peer: String? = if case .rosterKey(let id) = object.header.signer { id } else { nil }
      if rejection.followsRecording {
        // Logged every time: the hello was recorded against replay before this failed, so each refusal takes a new
        // hello its signer made, and a copy is refused as `replayed`.
        refused(rejection.reason, peer: peer, afterSignature: true)
      } else {
        logRefusal(afterSignaturesOf: Transcript.sessionID(of: object), rejection.reason, peer: peer)
      }
    } else {
      refused(rejection.reason, afterSignature: false)
    }
    counted(rejection)
  }

  /// A finish that failed its checks: refused, counted, and raised as its alerts say. A pending session takes one
  /// finish, so a copy of one refused after its signatures is refused as `session_unknown`, never for that reason
  /// again: such a refusal is logged every time.
  private func rejected(_ rejection: SessionRejection, peer: String?, countingHandshake: Bool = true) {
    refused(rejection.reason, peer: peer, afterSignature: rejection.followsSignatures)
    counted(rejection, countingHandshake: countingHandshake)
  }

  /// Logs `session_refused` for a hello refused after its signatures verified. While the session the hello names is
  /// held, its copies are logged once, as the first; otherwise once per refusal window per (signer, reason), with
  /// `suppressed` counting those not logged since.
  private func logRefusal(afterSignaturesOf id: SessionID, _ reason: String, peer: String?) {
    var metadata: Logger.Metadata = ["reason": "\(reason)"]
    if let peer { metadata["peer"] = "\(peer)" }
    switch firstRefusalWhileHeld(id) {
    case false?: return
    case true?: break
    case nil:
      let now = self.now
      guard let suppressed = alarms.withLock({ $0.helloRefusalLogged(reason, peer: peer, at: now) }) else {
        return
      }
      metadata["suppressed"] = "\(suppressed)"
    }
    logger.notice("session_refused", metadata: metadata)
  }

  /// Whether session `id` is held with no refusal of its hello logged yet, marking one logged; nil when it is not
  /// held.
  private func firstRefusalWhileHeld(_ id: SessionID) -> Bool? {
    state.withLock { state -> Bool? in
      if let pending = state.pending[id] {
        state.pending[id]?.refusalLogged = true
        return !pending.refusalLogged
      }
      if let open = state.open[id] {
        state.open[id]?.refusalLogged = true
        return !open.refusalLogged
      }
      if let routed = state.routed[id] {
        state.routed[id]?.refusalLogged = true
        return !routed.refusalLogged
      }
      return nil
    }
  }

  /// Counts a refused hello or finish, and raises the alerts it brings on.
  func counted(_ rejection: SessionRejection, countingHandshake: Bool = true) {
    if rejection == .object(.replayed) { metrics.increment(MetricCatalog.replayRejectsTotal) }
    counted(
      rejection.reason, suiteBelowFloor: rejection == .object(.suiteBelowFloor),
      countingHandshake: countingHandshake)
  }

  /// Counts a hello or finish refused for `reason`, and raises `session_handshake_refusals`, and
  /// `session_suite_below_floor` for one `suiteBelowFloor`, when they are due. A finish whose hello was already
  /// counted, as its pending session ended meanwhile, is not counted again under `handshakes_total`.
  private func counted(_ reason: String, suiteBelowFloor: Bool = false, countingHandshake: Bool = true) {
    let now = self.now
    if countingHandshake { countHandshake(.refused) }
    countEnvelopeReject(reason)
    let (refusalsRaised, suiteFloorRaised) = alarms.withLock { alarms -> (Bool, Int?) in
      let suiteFloor = suiteBelowFloor ? alarms.suiteBelowFloor(at: now) : nil
      return (alarms.refusal(at: now), suiteFloor)
    }
    if refusalsRaised {
      alerts.raise(
        .sessionHandshakeRefusals,
        [
          "threshold": "\(settings.refusalAlertThreshold)",
          "window_seconds": "\(settings.refusalAlertWindowSeconds)",
        ])
    }
    if let suppressed = suiteFloorRaised {
      alerts.raise(.sessionSuiteBelowFloor, ["suppressed": "\(suppressed)"])
    }
  }

  /// Counts a frame of an open session that opened and broke the rules, and raises `session_frame_rejected` every
  /// time: only the peer can seal a frame that opens, and each ends its session, so the hello and session limits bound
  /// them, and a flood of frames that do not open cannot hide one.
  private func frameRejectedAfterOpening(_ rejection: FrameRejection, in id: SessionID, of peer: String) {
    countEnvelopeReject(rejection.rawValue)
    alerts.raise(
      .sessionFrameRejected, ["session_id": "\(id)", "peer": "\(peer)", "reason": "\(rejection.rawValue)"])
  }

  /// Counts a refused frame of an open session that did not open, and raises `session_frame_rejected` at most once per
  /// window whatever session it names: anyone who has seen a session id can send one as often as they like.
  private func frameRejectedBeforeOpening(_ rejection: FrameRejection, in id: SessionID, of peer: String) {
    countEnvelopeReject(rejection.rawValue)
    let now = self.now
    guard let suppressed = alarms.withLock({ $0.frameRejected(at: now) }) else { return }
    alerts.raise(
      .sessionFrameRejected,
      [
        "session_id": "\(id)", "peer": "\(peer)", "reason": "\(rejection.rawValue)",
        "suppressed": "\(suppressed)",
      ])
  }

  /// Logged every time: the hello was recorded against replay before the limits were checked, so each refusal takes
  /// a new hello its signer made, and a copy is refused as `replayed`.
  private func refusedForCapacity(_ limit: SessionSettings.Setting, peer: String) {
    refused("capacity", peer: peer, afterSignature: true)
    countHandshake(.refused)
    if alarms.withLock({ $0.capacityReached() }) {
      alerts.raise(
        .sessionCapacityReached, ["limit": "\(limit.name)", "value": "\(settings[keyPath: limit.keyPath])"])
    }
  }

  /// Logs `session_refused`: a refusal made after a signature verified every time, as only a key the roster names
  /// can cause it (a finish's, capacity, or a hello's once recorded); one anyone can cause, before any signature verified, once per reason per
  /// refusal window, with `suppressed` counting those not logged since. A hello refused after its signatures is
  /// logged by ``logRefusal(afterSignaturesOf:_:peer:)``.
  package func refused(_ reason: String, peer: String? = nil, afterSignature: Bool) {
    var metadata: Logger.Metadata = ["reason": "\(reason)"]
    if let peer { metadata["peer"] = "\(peer)" }
    if !afterSignature {
      let now = self.now
      guard let suppressed = alarms.withLock({ $0.refusalLogged(reason, at: now) }) else { return }
      metadata["suppressed"] = "\(suppressed)"
    }
    logger.notice("session_refused", metadata: metadata)
  }

  func countHandshake(_ result: HandshakeResult) {
    metrics.increment(MetricCatalog.handshakesTotal, labels: [LabelValue(result)])
  }

  func countEnvelopeReject(_ reason: String) {
    metrics.increment(MetricCatalog.envelopeRejectsTotal, labels: [LabelValue(Reason(token: reason))])
  }

  /// `sessions_active`: the sessions open now, routed ones included and pending ones not counted, and, at the
  /// coordinator, `routed_sessions_active`: the routed ones alone. Read and set under the state lock, so the last set
  /// is of the last count.
  func publishActive() {
    state.withLock { state in
      metrics.set(MetricCatalog.sessionsActive, to: Double(state.open.count + state.routedOpenCount))
      if service == .coordinator {
        metrics.set(MetricCatalog.routedSessionsActive, to: Double(state.routedOpenCount))
      }
    }
  }

  /// Logs each session ended, withdrawing first the request it had in flight: every end of a session comes here. One
  /// that ended pending is counted `unfinished`, so every hello the table takes is counted once: opened at its finish,
  /// refused for a finish that fails, or unfinished. Each routed session's end is then given to `routedEnded`, and
  /// each of the store's own sessions' to `ownEnded`.
  func log(_ ended: [Ended]) {
    for session in ended { session.inFlight?.withdraw() }
    if !ended.isEmpty { publishActive() }
    let now = self.now
    for session in ended {
      if session.wasPending { countHandshake(.unfinished) }
      logger.info("session_closed", metadata: session.metadata(at: now))
    }
    let routed = ended.compactMap(\.routedEnd)
    if !routed.isEmpty { routedEnded(routed) }
    let own = ended.compactMap(\.ownEnd)
    if !own.isEmpty { ownEnded(own) }
  }
}

func seconds(_ duration: Duration) -> Double {
  Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
}

func milliseconds(_ duration: Duration) -> Int64 {
  duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
}

extension SessionRejection {
  /// Whether the responder refuses a hello or a finish for this reason only once its signatures verified
  /// (docs/spec/session.md, "The hello", "The finish"). A frame that does not open, or a pending session ended, is
  /// a refusal anyone who saw the session id can cause.
  fileprivate var followsSignatures: Bool {
    switch self {
    case .object(let rejection): rejection.followsSignatures ?? false
    // The coordinator refuses a routed hello as `responder_not_serving` once it verified and was recorded
    // (docs/spec/session.md, "Routed sessions").
    case .signersNotAuthorized, .body, .responderMismatch, .invalidPublicKey, .initiatorMismatch,
      .transcriptMismatch, .keyGenerationFailed, .signingFailed, .sealingFailed, .responderNotServing:
      true
    case .frame, .pendingEnded, .invalidEncapsulation, .suiteMismatch, .responderNotRouting:
      false
    }
  }

  /// Whether the responder refuses a hello for this reason only once it has recorded it against replay: it could not
  /// make Kr, sign its accept or set up its sending context; or, at the coordinator, a routed hello's responder does
  /// not serve.
  fileprivate var followsRecording: Bool {
    [.keyGenerationFailed, .signingFailed, .sealingFailed, .responderNotServing].contains(self)
  }
}

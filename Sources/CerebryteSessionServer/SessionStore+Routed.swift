import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import Foundation

// The routed sessions the coordinator carries for a responder other than itself (docs/spec/session.md, "Routed
// sessions"). It holds no key of theirs and opens nothing: it keeps each one's initiator, responder, origin and the
// counter each direction has reached, read from the cleartext headers, and counts it with its own sessions toward
// every limit. The coordinator's session service forwards what it takes over the responder's link.

/// A routed session the store ended, which its link is to be told of: its responder sent an `ended` when `reason` is
/// set, and the initiators waiting on its frames still out answered `session_unknown` at once.
package struct RoutedEnd: Equatable, Sendable {
  package let sessionID: SessionID
  /// The responder whose link the `ended` goes on.
  package let responder: String
  /// The link request id of the hello that opened the session, kept when the link it came on has been replaced; nil
  /// when the hello was never forwarded.
  package let requestID: UInt64?
  /// What the `ended` tells the responder (docs/spec/link.md, "`ended`"); nil when no `ended` is sent: the session
  /// ended for a reason the link has no name for, or its hello was never forwarded.
  package let reason: LinkEndReason?
  /// The tickets of the session's frames forwarded and not yet settled: the one in flight, then the closes. None will
  /// settle, so each waiter is answered at once.
  package let tickets: [UInt64]
}

extension SessionCloseReason {
  /// What an `ended` tells a routed session's responder when the coordinator ends the session for this; nil when no
  /// `ended` is sent.
  var routedEnd: LinkEndReason? {
    switch self {
    case .idle: .idle
    case .maximumAge: .aged
    case .rosterEntryChanged, .epochChanged, .responderNotServing: .rosterChanged
    case .evicted: .evicted
    case .clockReset: .clockReset
    case .answerLost: .answerLost
    // The responder's own pending wait ends its side of a pending session; it ended itself a session whose close it
    // acknowledged; and the coordinator closes its links as it stops, which ends nothing at the responder.
    // A responder that ended the session itself knows.
    // Each end of a link that closed ends the sessions with a frame on it unanswered.
    // Only a session the store answers over a link, never a routed one, is ended by its link's listener.
    case .pendingExpired, .peerClosed, .frameRejected, .frameLimit, .sealingFailed, .shutdown,
      .exchangeAbandoned, .responderEnded, .linkClosed, .listenerEnded:
      nil
    }
  }
}

/// A frame of a routed session the store took, to forward to its responder unchanged, and to settle once answered
/// (``SessionStore/settleRouted(_:opened:)``). The store keeps none of its bytes.
package struct AdmittedRoutedFrame: Equatable, Sendable {
  /// Names the frame among those the store took, so each is settled once.
  package let ticket: UInt64
  package let sessionID: SessionID
  /// The responder to forward it to.
  package let responder: String
  package let type: FrameType
  package let counter: UInt32
  /// The counter a response frame answering it must carry: the next of the responder's direction.
  package let responseCounter: UInt32
}

/// Why the store refused a frame of a routed session, which it then does not forward. A frame refused
/// ``rate`` or ``inFlight`` never reached the responder, so its initiator may send the same bytes again.
package enum RoutedFrameRefusal: Error, Equatable, Sendable {
  /// The frame is not laid out as a session frame.
  case malformed
  /// It names no routed session held for its origin, or one that ended as it arrived; or, settled, it is not out.
  case unknown
  /// Its counter is not the one its direction has reached.
  case counter
  /// The session has had as many frames forwarded this second as the coordinator allows.
  case rate
  /// The session has an exchange in flight already: its hello's, or a frame other than a close.
  case inFlight
  /// The finish of a pending session found its initiator over its handshake budget: the session was let go.
  case overBudget(retryAfterSeconds: Int64)

  /// The result the refusal is counted under, when it is one of a routed session the store holds.
  var result: RoutedFrameResult? {
    switch self {
    case .malformed, .unknown, .overBudget: nil
    case .counter: .refusedCounter
    case .rate: .refusedRate
    case .inFlight: .refusedInFlight
    }
  }
}

extension SessionStore {
  /// Where a routed session is in its handshake.
  enum RoutedPhase: Sendable {
    /// Its hello is on its way to the responder, or held to be.
    case awaitingAccept
    /// The responder accepted its hello; it waits for its finish.
    case pending
    /// The responder acknowledged its finish.
    case open
  }

  struct Routed {
    let peer: Peer
    let responder: String
    /// The responder's roster entry its hello was checked under: a session to it ends once the roster gives another,
    /// a new identity key included, as its accept was signed under this one.
    let responderEntry: RosterIdentity?
    /// The listener its hello arrived on: only a frame from there finds it.
    let origin: RequestOrigin
    var phase = RoutedPhase.awaitingAccept
    /// The link request id its hello was forwarded with, once it was: what an `ended` for it carries from then on,
    /// whatever link that goes on.
    var requestID: UInt64?
    /// When the store held it, which its pending wait runs from.
    let heldAt: Int64
    let started: ContinuousClock.Instant
    /// When its finish was acknowledged, which its maximum age runs from.
    var openedAt: Int64?
    /// The counter the initiator's next frame must carry: it moves only once the responder's answer shows a frame
    /// opened.
    var toResponder: UInt32 = 0
    /// The counter the responder's next response frame must carry.
    var toInitiator: UInt32 = 0
    /// When a frame of it last opened, either way.
    var lastFrameAt: Int64
    /// The ticket and counter of the frame other than a close that was forwarded and not yet settled: the one
    /// exchange it may have in flight.
    var inFlight: (ticket: UInt64, counter: UInt32)?
    /// The tickets of the closes forwarded and not yet settled, each settled once.
    var closes: Set<UInt64> = []
    /// The whole second of the monotonic clock its frames were last forwarded in, and how many were.
    var forwarded: (second: Int64, frames: Int64)?
    /// When the window of its refused frames began, how many were refused in it, and whether that raised
    /// `routed_frames_refused`.
    var refusals: (since: Int64, count: Int64, raised: Bool)?
    /// Where it comes among the pending sessions the store has held.
    let admission: UInt64
    /// Whether a refusal of a copy of its hello has been logged.
    var refusalLogged = false

    var isOpen: Bool { phase == .open }

    /// Where it comes in the order a hello at its initiator's limit ends sessions in, as one of the coordinator's own
    /// would.
    var rank: EvictionRank {
      guard isOpen else { return .pending(admission: admission) }
      return inFlight == nil ? .open(lastFrameAt: lastFrameAt) : .answering(lastFrameAt: lastFrameAt)
    }

    /// Counts a frame refused at `now`, and answers whether that raises `routed_frames_refused`: more than
    /// `threshold` refused within a window of `window` seconds, which begins with the first refusal after the last
    /// window; once per window. A window that began after `now`, by a clock a reset took back, is over.
    mutating func refused(at now: Int64, threshold: Int64, window: Int64) -> Bool {
      let held = refusals.flatMap { (0..<window).contains(now - $0.since) ? $0 : nil }
      let counted = (since: held?.since ?? now, count: (held?.count ?? 0) + 1, raised: held?.raised ?? false)
      let raises = !counted.raised && counted.count > threshold
      refusals = (counted.since, counted.count, counted.raised || raises)
      return raises
    }
  }

  // MARK: Hellos

  /// Checks routed `hello`, which arrived on `origin`, under the current roster, and holds its session awaiting its
  /// responder's accept: the hello to forward as it was received. `coordinatorID` is the roster id the coordinator
  /// answers as, which no routed hello may be addressed to. In this order, each refusal ending the checks:
  ///
  /// 1. the checks of ``RoutedHelloVerifier``, within one of the coordinator's verifications: with none free the hello
  ///    is refused unchecked, `verification_busy`, and nothing is recorded;
  /// 2. the hello is recorded against replay;
  /// 3. the limits on sessions, as for a hello to the coordinator, counting its own sessions and routed ones together,
  ///    and its initiator's `sessions_per_identity`, at which one of the initiator's sessions of either kind is
  ///    ended to make room once the hello is held;
  /// 4. its initiator's handshake budget is charged;
  /// 5. its responder holds a routed service's serving permission now (`responder_not_serving`);
  /// 6. through a relay, its initiator's roster entry is marked `client` and its responder's `serve`
  ///    (`relay_not_allowed`);
  /// 7. its responder holds a link (`responder_unavailable`);
  /// 8. the session would not end at once under the roster held as it is held, which may have moved on since the hello
  ///    was checked: as ``refusal(ofStale:)`` says.
  ///
  /// A hello refused after it was recorded is refused for good: its initiator signs a new one. One refused at 3 or
  /// later ends no session to make room.
  package func openRouted(
    _ hello: Data, as coordinatorID: String, from origin: RequestOrigin
  ) throws(SessionRefusal) -> RoutedHello {
    let started = ContinuousClock.now
    guard let trust = roster() else {
      refused("roster_unavailable", afterSignature: false)
      countHandshake(.refused)
      throw .rosterUnavailable
    }
    let verifier = RoutedHelloVerifier(
      coordinatorID: coordinatorID, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen,
      clock: clock, replayStore: replayStore)
    let check = { () throws(SessionRejection) -> RoutedHello in try verifier.commit(verifier.check(hello)) }
    let checked: RoutedHello?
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
    guard let routed = checked else {
      countHandshake(.refused)
      throw .verificationBusy
    }
    let document = trust.roster.document
    let peer = Peer(
      id: routed.initiator, entry: document.identities.first { $0.id == routed.initiator },
      epoch: document.epoch, rosterVersion: trust.roster.rosterVersion)
    let responderEntry = document.identities.first { $0.id == routed.responder }
    let responderMarks = responderEntry?.relay ?? []
    let now = self.now
    let serving = serves(routed.responder, under: trust.roster, at: now)
    let linked = holdsLink(routed.responder)
    // The roster held now, which may have moved on since the hello was checked.
    let current = roster()
    let (admission, ended) = state.withLock { state -> (Admission, [Ended]) in
      var ended = sweep(&state, at: now, under: current)
      guard !state.holds(routed.sessionID) else { return (.duplicate, ended) }
      let evicting = evictions(in: state, toHoldOneMoreOf: peer.id)
      if let full = fullLimit(of: state, evicting: evicting) { return (.full(full), ended) }
      if let refusal = rateLimits?.spend(.handshake, by: peer.id) { return (.overBudget(refusal), ended) }
      guard serving else { return (.responderNotServing, ended) }
      if origin == .relay,
        !(peer.entry?.relay ?? []).contains(.client) || !responderMarks.contains(.serve)
      {
        return (.relayNotAllowed, ended)
      }
      guard linked else { return (.responderUnavailable, ended) }
      let held = Routed(
        peer: peer, responder: routed.responder, responderEntry: responderEntry, origin: origin, heldAt: now,
        started: started, lastFrameAt: now, admission: state.admissions + 1)
      if let reason = closure(of: held, at: now, under: current) { return (.stale(reason), ended) }
      ended += evict(evicting, from: &state)
      state.admissions += 1
      state.routed[routed.sessionID] = held
      return (.held, ended)
    }
    log(ended)
    if let refusal = refusal(of: admission, sessionID: routed.sessionID, peer: peer.id) { throw refusal }
    return routed
  }

  /// Whether `responder` holds a routed service's serving permission at `now`: an active, unexpired node with a live
  /// binding to a role that grants it. A verified roster grants each only to nodes, and only with no condition.
  private func serves(_ responder: String, under roster: VerifiedRoster, at now: Int64) -> Bool {
    let grants = GrantEvaluator(roster: roster)
    return RoutedService.allCases.contains {
      grants.holds($0.service.permission, by: responder, evidence: .none, at: now) == .allowed
    }
  }

  /// Records the link request id the hello of routed session `id` was forwarded with, the first time it is; answers
  /// whether the session is still held.
  package func routedHelloForwarded(_ id: SessionID, requestID: UInt64) -> Bool {
    state.withLock { state in
      guard state.routed[id] != nil else { return false }
      if state.routed[id]?.requestID == nil { state.routed[id]?.requestID = requestID }
      return true
    }
  }

  /// Holds routed session `id` pending, as its responder accepted its hello, to take its finish; answers whether it was
  /// held awaiting that accept.
  package func routedAccepted(_ id: SessionID) -> Bool {
    state.withLock { state in
      guard state.routed[id]?.phase == .awaitingAccept else { return false }
      state.routed[id]?.phase = .pending
      return true
    }
  }

  /// Lets routed session `id` go, still awaiting its accept, as its hello was refused for `reason`: by its responder,
  /// or `responder_unavailable` once the link gave no answer. It ends nothing at the responder, which holds no session
  /// for a hello it refused, and whose own pending wait ends one it may hold for a hello whose answer never came. The
  /// hello is counted refused and logged every time, as it was recorded; `checkedHere` counts it under
  /// `envelope_rejects_total` too, for a reason of the coordinator's own. A session no longer held was counted as it
  /// ended.
  package func routedHelloRefused(_ id: SessionID, reason: String, checkedHere: Bool) {
    let peer = state.withLock { state -> String? in
      guard let routed = state.routed[id], routed.phase == .awaitingAccept else { return nil }
      state.routed[id] = nil
      return routed.peer.id
    }
    guard let peer else { return }
    refused(reason, peer: peer, afterSignature: true)
    countHandshake(.refused)
    if checkedHere { countEnvelopeReject(reason) }
  }

  // MARK: Frames

  /// Whether `frame` names a routed session held for `origin`, from its header alone: what tells a frame to forward
  /// from one of the coordinator's own sessions.
  package func routes(_ frame: Data, from origin: RequestOrigin) -> Bool {
    guard let id = Frame.sessionID(of: frame) else { return false }
    return state.withLock { $0.routed[id]?.origin == origin }
  }

  /// Whether `frame`, which ``admitRouted(_:from:)`` took, is still out: neither settled nor ended with its session.
  package func isOut(_ frame: AdmittedRoutedFrame) -> Bool {
    state.withLock { state in state.routed[frame.sessionID].map { Self.holds(frame, out: $0) } ?? false }
  }

  /// Whether `routed` has `frame` out: in flight, or among its closes.
  private static func holds(_ frame: AdmittedRoutedFrame, out routed: Routed) -> Bool {
    frame.type == .close ? routed.closes.contains(frame.ticket) : routed.inFlight?.ticket == frame.ticket
  }

  /// Takes `frame`, from `origin`, to forward to its routed session's responder, from its cleartext header alone, in
  /// this order:
  ///
  /// 1. it is laid out as a session frame (``RoutedFrameRefusal/malformed``), and names a routed session held for
  ///    `origin` that need not end as the frame arrives (``RoutedFrameRefusal/unknown``): one that must is ended
  ///    first;
  /// 2. its counter is the one the initiator's direction has reached, or, for a `close` sent while a frame is in
  ///    flight, the one after (``RoutedFrameRefusal/counter``);
  /// 3. fewer than `routed_frames_per_second` of the session's frames were forwarded in this second of the monotonic
  ///    clock (``RoutedFrameRefusal/rate``);
  /// 4. the session has no exchange in flight: its hello's, as no frame of it can be sealed before its accept, or a
  ///    frame other than a `close`, as a `close` is forwarded even then; and, for a `close`, fewer than two closes
  ///    are out (``RoutedFrameRefusal/inFlight``);
  /// 5. the finish of a pending session is charged one unit of its initiator's handshake budget, and over it the
  ///    session is let go, its responder told nothing (``RoutedFrameRefusal/overBudget(retryAfterSeconds:)``).
  ///
  /// A frame refused at 2 to 4 is counted under its result in `routed_frames_total`, and toward the session's
  /// `routed_frames_refused`. One taken counts toward the rate, a `close` too, whether or not it then opens, and is
  /// out until settled. One refused at 3 or 4 never reached the responder, so its initiator may send the same bytes
  /// again. A junk frame with the right counter, which a party on the path that sees the session id can send, takes
  /// the exchange in flight for a round trip: the genuine frame refused meanwhile is sent again, as the same party could
  /// delay it by dropping it.
  ///
  /// Every frame taken must be settled exactly once with ``settleRouted(_:opened:)``, unopened when it was never
  /// written to the link or its answer timed out: until then it holds the session's exchange in flight, or a place
  /// among its closes, and a frame in flight keeps the session from being idle, so one never settled would hold it
  /// open until its maximum age.
  package func admitRouted(
    _ frame: Data, from origin: RequestOrigin
  ) throws(RoutedFrameRefusal) -> AdmittedRoutedFrame {
    guard let header = Frame.header(of: frame) else {
      countEnvelopeReject(FrameRejection.malformed.rawValue)
      throw .malformed
    }
    let id = header.sessionID
    let now = self.now
    let second = elapsed().components.seconds
    let trust = roster()
    // The initiator to name in `routed_frames_refused` when this refusal raises it.
    let (outcome, ended, alerting, overBudget) = state.withLock {
      state -> (Result<AdmittedRoutedFrame, RoutedFrameRefusal>, [Ended], String?, OverBudgetFinish?) in
      guard var routed = state.routed[id], routed.origin == origin else {
        return (.failure(.unknown), [], nil, nil)
      }
      if let reason = closure(of: routed, at: now, under: trust) {
        state.routed[id] = nil
        return (.failure(.unknown), [Ended(id, routed, reason)], nil, nil)
      }
      let before = routed
      state.routedTickets += 1
      let outcome = Self.admission(
        of: header, ticket: state.routedTickets, to: &routed, at: second,
        perSecond: linkSettings.routedFramesPerSecond)
      // Charged once it is to be forwarded, as its hello was (docs/spec/session.md, "Routed sessions"): a finish
      // refused over the rate or while an exchange is in flight is not, so sent again it is charged once.
      if case .success = outcome, header.type == .finish, before.phase == .pending,
        let refusal = rateLimits?.spend(.handshake, by: before.peer.id)
      {
        state.routed[id] = nil
        let tickets = Ended(id, before, .pendingExpired).routedEnd
        return (
          .failure(.overBudget(retryAfterSeconds: refusal.wait)), [], nil, OverBudgetFinish(refusal, tickets)
        )
      }
      let raises =
        if case .failure = outcome {
          routed.refused(
            at: now, threshold: linkSettings.routedFramesRefusedAlertThreshold,
            window: linkSettings.routedFramesRefusedAlertWindowSeconds)
        } else { false }
      state.routed[id] = routed
      return (outcome, [], raises ? routed.peer.id : nil, nil)
    }
    log(ended)
    if let overBudget {
      // Let go as a refused finish lets its pending session go: no `session_closed`, and its hello counted refused.
      rateLimits?.report(overBudget.refusal)
      countHandshake(.refused)
      if let end = overBudget.closes, !end.tickets.isEmpty { routedEnded([end]) }
    }
    switch outcome {
    case .success(let admitted): return admitted
    case .failure(let refusal):
      // A finish over its budget was counted as its hello's refusal, above.
      if let result = refusal.result {
        metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(result)])
      } else if case .unknown = refusal {
        countUnknown()
      }
      if let peer = alerting {
        alerts.raise(
          .routedFramesRefused,
          [
            "session_id": "\(id)", "peer": "\(peer)",
            "threshold": "\(linkSettings.routedFramesRefusedAlertThreshold)",
            "window_seconds": "\(linkSettings.routedFramesRefusedAlertWindowSeconds)",
          ])
      }
      throw refusal
    }
  }

  /// The closes one routed session may have out at once: one, and a copy sent again before the first was answered.
  static let closesOut = 2

  /// A pending routed session let go as its finish found its initiator over budget: the refusal, and the closes it had
  /// out, whose waiters are answered at once, with no `ended`.
  private struct OverBudgetFinish {
    let refusal: RateLimits.Refusal
    let closes: RoutedEnd?

    init(_ refusal: RateLimits.Refusal, _ closes: RoutedEnd?) {
      self.refusal = refusal
      self.closes = closes
    }
  }

  /// Steps 2 to 4 of ``admitRouted(_:from:)`` for the frame `header` begins, which charge it to `routed`'s rate and
  /// put it out, as `ticket`, when it passes.
  private static func admission(
    of header: (type: FrameType, sessionID: SessionID, counter: UInt32), ticket: UInt64,
    to routed: inout Routed, at second: Int64, perSecond: Int64
  ) -> Result<AdmittedRoutedFrame, RoutedFrameRefusal> {
    let isClose = header.type == .close
    let next = routed.toResponder
    let closesAfterInFlight = isClose && routed.inFlight != nil && next < .max && header.counter == next + 1
    guard header.counter == next || closesAfterInFlight else { return .failure(.counter) }
    let forwarded = routed.forwarded.flatMap { $0.second == second ? $0.frames : nil } ?? 0
    guard forwarded < perSecond else { return .failure(.rate) }
    let hasRoom = isClose ? routed.closes.count < Self.closesOut : routed.inFlight == nil
    guard routed.phase != .awaitingAccept, hasRoom else { return .failure(.inFlight) }
    routed.forwarded = (second, forwarded + 1)
    if isClose {
      routed.closes.insert(ticket)
    } else {
      routed.inFlight = (ticket, header.counter)
    }
    return .success(
      AdmittedRoutedFrame(
        ticket: ticket, sessionID: header.sessionID, responder: routed.responder, type: header.type,
        counter: header.counter, responseCounter: routed.toInitiator))
  }

  /// Settles `frame`, which ``admitRouted(_:from:)`` took, once its responder answered: whether the answer showed it
  /// `opened`, as a response frame at its ``AdmittedRoutedFrame/responseCounter`` does, or the acknowledgment of a
  /// finish or a close. It is no longer out. One that opened is the session's activity and moves its initiator's
  /// counter past it, a request's response the responder's too; a finish opens the session, and a close ends it. One
  /// that did not open moves nothing.
  ///
  /// Every frame ``admitRouted(_:from:)`` took is settled exactly once, as `opened: false` when it was never written to
  /// the link or its answer timed out: a frame left in flight keeps its session from being idle until its maximum age.
  /// Throws ``RoutedFrameRefusal/unknown``, and counts nothing, when the frame is not out: its session ended
  /// meanwhile, or it was settled already. Its initiator, if still waiting, is answered `session_unknown` then.
  package func settleRouted(_ frame: AdmittedRoutedFrame, opened: Bool) throws(RoutedFrameRefusal) {
    let now = self.now
    let settled = state.withLock { state -> (routed: Routed, ended: [Ended], nowOpen: Bool)? in
      guard var routed = state.routed[frame.sessionID] else { return nil }
      if frame.type == .close {
        guard routed.closes.remove(frame.ticket) != nil else { return nil }
      } else {
        guard routed.inFlight?.ticket == frame.ticket else { return nil }
        routed.inFlight = nil
      }
      guard opened else {
        state.routed[frame.sessionID] = routed
        return (routed, [], false)
      }
      routed.toResponder = max(routed.toResponder, frame.counter &+ 1)
      routed.lastFrameAt = now
      var nowOpen = false
      switch frame.type {
      case .finish where routed.phase == .pending:
        routed.phase = .open
        routed.openedAt = now
        nowOpen = true
      case .request: routed.toInitiator = frame.responseCounter &+ 1
      case .close:
        state.routed[frame.sessionID] = nil
        return (routed, [Ended(frame.sessionID, routed, .peerClosed)], false)
      case .finish, .response: break
      }
      state.routed[frame.sessionID] = routed
      return (routed, [], nowOpen)
    }
    guard let settled else { throw .unknown }
    if opened {
      metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(RoutedFrameResult.opened)])
    }
    log(settled.ended)
    guard settled.nowOpen else { return }
    let elapsed = ContinuousClock.now - settled.routed.started
    countHandshake(.opened)
    metrics.observe(MetricCatalog.handshakeSeconds, seconds: seconds(elapsed))
    publishActive()
    logger.info(
      "session_opened",
      metadata: [
        "session_id": "\(frame.sessionID)", "peer": "\(settled.routed.peer.id)",
        "kind": "\(settled.routed.peer.entry?.kind.rawValue ?? "unknown")",
        "roster_version": "\(settled.routed.peer.rosterVersion)", "handshake_ms": "\(milliseconds(elapsed))",
      ])
  }

  // MARK: Closure

  /// Ends every routed session `responder` answers that has to end now, as a sweep would: its link is being closed, as
  /// it may no longer serve or the roster gave it a new identity key (docs/spec/link.md, "Limits"). A session opened
  /// under its responder's entry the roster holds now, as over a link signed in with the new key, goes on. Each end is
  /// told to its link, as every other.
  package func sweepRouted(to responder: String) {
    let now = self.now
    let trust = roster()
    let ended = state.withLock { state -> [Ended] in
      var ended: [Ended] = []
      for (id, routed) in state.routed where routed.responder == responder {
        guard let reason = closure(of: routed, at: now, under: trust) else { continue }
        state.routed[id] = nil
        ended.append(Ended(id, routed, reason))
      }
      return ended
    }
    log(ended)
  }

  /// Ends routed session `id`, as its responder told the coordinator in an `ended`, for `reason`, a token it is not
  /// held to: only `responder`'s own session, so a link ends no session of another responder's. The responder is told
  /// nothing back. A session not held is no matter: answers whether one ended.
  @discardableResult
  package func responderEnded(_ id: SessionID, by responder: String, reason: String) -> Bool {
    let ended = state.withLock { state -> Ended? in
      guard let routed = state.routed[id], routed.responder == responder else { return nil }
      state.routed[id] = nil
      var ended = Ended(id, routed, .responderEnded)
      ended.responderReason = reason
      return ended
    }
    guard let ended else { return false }
    log([ended])
    return true
  }

  /// Ends the routed session `frame` is of, as `reason`, when `frame` is still out: its exchange came to nothing after
  /// it was written, so neither the coordinator nor the responder knows whether it opened, and the session cannot go
  /// on. A session that ended already is no matter: answers whether one ended.
  @discardableResult
  package func answerLost(to frame: AdmittedRoutedFrame, _ reason: SessionCloseReason) -> Bool {
    let ended = state.withLock { state -> Ended? in
      guard let routed = state.routed[frame.sessionID], Self.holds(frame, out: routed) else { return nil }
      state.routed[frame.sessionID] = nil
      return Ended(frame.sessionID, routed, reason)
    }
    guard let ended else { return false }
    metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(RoutedFrameResult.answerLost)])
    log([ended])
    return true
  }

  /// Why routed session `routed` has to end at `now`: a pending one past its wait, an open one idle too long or too
  /// old, or either whose initiator's or responder's roster entry or the roster's epoch changed since its hello, or
  /// whose responder may no longer serve. An open one with a frame in flight is not idle.
  func closure(of routed: Routed, at now: Int64, under trust: RosterHolder.Trust?) -> SessionCloseReason? {
    if let openedAt = routed.openedAt {
      if routed.inFlight == nil, now - routed.lastFrameAt > settings.idleSeconds { return .idle }
      if now - openedAt > settings.maximumAgeSeconds { return .maximumAge }
    } else if now - routed.heldAt > settings.pendingSeconds {
      return .pendingExpired
    }
    if let reason = closure(of: routed.peer, under: trust) { return reason }
    // Its responder is judged as its initiator is, whether or not it holds a link, and must still serve.
    guard let roster = trust?.roster,
      roster.document.identities.first(where: { $0.id == routed.responder }) == routed.responderEntry
    else { return .rosterEntryChanged }
    return serves(routed.responder, under: roster, at: now) ? nil : .responderNotServing
  }
}

import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import Foundation

// The routed sessions the coordinator carries for a responder other than itself (docs/spec/session.md, "Routed
// sessions"). It holds no key of theirs and opens nothing: it keeps each one's initiator, responder, origin and the
// counter each direction has reached, read from the cleartext headers, and counts it with its own sessions toward
// every limit. Nothing reaches this path from the API yet.

/// A routed session the coordinator ended, which its responder is to be sent as an `ended` on its link
/// (docs/spec/link.md, "`ended`").
package struct RoutedEnd: Equatable, Sendable {
  package let sessionID: SessionID
  /// The responder whose link the `ended` goes on.
  package let responder: String
  /// The link request id of the hello that opened the session, kept when the link it came on has been replaced.
  package let requestID: UInt64
  package let reason: LinkEndReason
  /// The session's frames the store took and its responder had not answered: the one in flight, if it was unsettled,
  /// then those waiting behind it. None will settle, so each is to be answered at once as of no session.
  package let frames: [AdmittedRoutedFrame]
}

extension SessionCloseReason {
  /// What an `ended` tells a routed session's responder when the coordinator ends the session for this; nil when it
  /// tells nothing.
  var routedEnd: LinkEndReason? {
    switch self {
    case .idle: .idle
    case .maximumAge: .aged
    case .rosterEntryChanged, .epochChanged: .rosterChanged
    case .evicted: .evicted
    case .clockReset: .clockReset
    // The responder's own pending wait ends its side of a pending session; it ended itself a session whose close it
    // acknowledged; and the coordinator closes its links as it stops, which ends nothing at the responder.
    case .pendingExpired, .peerClosed, .frameRejected, .frameLimit, .sealingFailed, .shutdown,
      .exchangeAbandoned:
      nil
    }
  }
}

/// A frame of a routed session the store took, to forward to its responder unchanged, at once or once the frame in
/// flight ahead of it settles, and to settle once answered (``SessionStore/settleRouted(_:opened:)``).
package struct AdmittedRoutedFrame: Equatable, Sendable {
  /// Names the frame among those the store took.
  package let ticket: UInt64
  package let sessionID: SessionID
  /// The responder to forward it to.
  package let responder: String
  package let type: FrameType
  package let counter: UInt32
  /// The counter a response frame answering it must carry: the next of the responder's direction.
  package let responseCounter: UInt32
  /// The frame as it was received.
  package let frame: Data
  /// The whole second of the monotonic clock it was charged to its session's rate in, which it is given back in if it
  /// does not open.
  let second: Int64
}

/// What the store made of a frame of a routed session it took.
package enum RoutedAdmission: Equatable, Sendable {
  /// Forward it now.
  case forward(AdmittedRoutedFrame)
  /// It waits behind the frame in flight, to be forwarded or refused as that settles.
  case queued(AdmittedRoutedFrame)
}

/// A frame that waited behind the one in flight, refused as that settled: to be answered as if refused on arrival.
package struct RefusedRoutedFrame: Equatable, Sendable {
  package let frame: AdmittedRoutedFrame
  package let refusal: RoutedFrameRefusal
}

/// What follows from a settled frame of a routed session.
package struct RoutedSettlement: Equatable, Sendable {
  /// The frame that waited behind it and is in flight now, to forward.
  package let next: AdmittedRoutedFrame?
  /// The frames that waited behind it and are refused now.
  package let refused: [RefusedRoutedFrame]
}

/// Why the store refused a frame of a routed session, which it then does not forward.
package enum RoutedFrameRefusal: Error, Equatable, Sendable {
  /// The frame is not laid out as a session frame.
  case malformed
  /// It names no routed session held for its origin, or one that ended as it arrived.
  case unknown
  /// Its counter is not the one its direction has reached.
  case counter
  /// The session has had as many frames forwarded this second as the coordinator allows.
  case rate
  /// The session has an exchange in flight the frame cannot wait behind: its hello's, or a frame with as many bytes
  /// waiting behind it already as `routed_session_bytes_in_flight` allows.
  case inFlight

  /// The result the refusal is counted under, when it is one of a routed session the store holds.
  var result: RoutedFrameResult? {
    switch self {
    case .malformed, .unknown: nil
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
    /// The frame other than a close that was forwarded and not yet answered: the one exchange it may have in flight.
    var inFlight: AdmittedRoutedFrame?
    /// The frames with the right counter that arrived while one was in flight, in order: each is forwarded in turn as
    /// the one ahead of it settles without opening.
    var waiting: [AdmittedRoutedFrame] = []
    /// The whole second of the monotonic clock its frames were last charged to its rate in, and how many are charged
    /// to it: those forwarded in it that opened or have yet to settle.
    var charged: (second: Int64, frames: Int64)?
    /// When the window of its refused frames began, how many were refused in it, and whether that raised
    /// `routed_frames_refused`.
    var refusals: (since: Int64, count: Int64, raised: Bool)?
    /// Where it comes among the pending sessions the store has held.
    let admission: UInt64
    /// Whether a refusal of a copy of its hello has been logged.
    var refusalLogged = false

    var isOpen: Bool { phase == .open }

    var waitingBytes: Int { waiting.reduce(0) { $0 + $1.frame.count } }

    /// Gives back the place `frame` took in the rate, when it took it in the second the rate counts now.
    mutating func giveBack(_ frame: AdmittedRoutedFrame) {
      guard let charged, charged.second == frame.second, charged.frames > 0 else { return }
      self.charged = (charged.second, charged.frames - 1)
    }

    /// Puts the first frame waiting in flight, and answers it, to forward.
    mutating func forwardNext() -> AdmittedRoutedFrame? {
      guard !waiting.isEmpty else { return nil }
      let next = waiting.removeFirst()
      inFlight = next
      return next
    }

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
  ///    (`relay_not_allowed`).
  ///
  /// A hello refused after it was recorded is refused for good: its initiator signs a new one.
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
    let responderMarks = document.identities.first { $0.id == routed.responder }?.relay ?? []
    let now = self.now
    let serving = serves(routed.responder, under: trust.roster, at: now)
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
      ended += evict(evicting, from: &state)
      state.admissions += 1
      state.routed[routed.sessionID] = Routed(
        peer: peer, responder: routed.responder, origin: origin, heldAt: now, started: started,
        lastFrameAt: now, admission: state.admissions)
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

  // MARK: Frames

  /// Takes `frame`, from `origin`, to forward to its routed session's responder, from its cleartext header alone, in
  /// this order:
  ///
  /// 1. it is laid out as a session frame (``RoutedFrameRefusal/malformed``), and names a routed session held for
  ///    `origin` that need not end as the frame arrives (``RoutedFrameRefusal/unknown``): one that must is ended
  ///    first;
  /// 2. its counter is the one the initiator's direction has reached, or, for a `close` sent while a frame is in
  ///    flight, the one after (``RoutedFrameRefusal/counter``);
  /// 3. fewer of the session's frames than `routed_frames_per_second` were forwarded in this second of the monotonic
  ///    clock and have opened or yet to settle (``RoutedFrameRefusal/rate``);
  /// 4. no frame of the session can be sealed before its accept, while its hello's exchange is in flight; while a
  ///    frame other than a `close` is, one more waits behind it only within `routed_session_bytes_in_flight` of
  ///    frames waiting (``RoutedFrameRefusal/inFlight``). A `close` is forwarded at once even then.
  ///
  /// A frame refused at 2 to 4 is counted under its result in `routed_frames_total`, and toward the session's
  /// `routed_frames_refused`. One taken counts toward the rate until it settles, and is given back then unless it
  /// opened, so a frame that does not open holds no place: the frame with the same counter waiting behind it is
  /// forwarded next. The frame anyone who reads the session id can send therefore takes the one exchange in flight
  /// for a round trip, never the genuine frame's turn.
  package func admitRouted(
    _ frame: Data, from origin: RequestOrigin
  ) throws(RoutedFrameRefusal) -> RoutedAdmission {
    guard let header = Frame.header(of: frame) else {
      countEnvelopeReject(FrameRejection.malformed.rawValue)
      throw .malformed
    }
    let id = header.sessionID
    let now = self.now
    let second = elapsed().components.seconds
    let trust = roster()
    // The initiator to name in `routed_frames_refused` when this refusal raises it.
    let (outcome, ended, alerting) = state.withLock {
      state -> (Result<RoutedAdmission, RoutedFrameRefusal>, [Ended], String?) in
      guard var routed = state.routed[id], routed.origin == origin else {
        return (.failure(.unknown), [], nil)
      }
      if let reason = closure(of: routed, at: now, under: trust) {
        state.routed[id] = nil
        return (.failure(.unknown), [Ended(id, routed, reason)], nil)
      }
      state.routedTickets += 1
      let outcome = Self.admission(
        of: frame, header, ticket: state.routedTickets, to: &routed, at: second, under: linkSettings)
      let raises = if case .failure = outcome { refused(in: &routed, at: now) } else { false }
      state.routed[id] = routed
      return (outcome, [], raises ? routed.peer.id : nil)
    }
    log(ended)
    switch outcome {
    case .success(let admission): return admission
    case .failure(let refusal):
      if let result = refusal.result {
        metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(result)])
      } else {
        countUnknown()
      }
      if let peer = alerting { raiseRoutedFramesRefused(id, peer: peer) }
      throw refusal
    }
  }

  /// Steps 2 to 4 of ``admitRouted(_:from:)`` for `frame`, which `header` begins, which charge it to `routed`'s rate
  /// and put it in flight or behind the frame in flight when it passes.
  private static func admission(
    of frame: Data, _ header: (type: FrameType, sessionID: SessionID, counter: UInt32), ticket: UInt64,
    to routed: inout Routed, at second: Int64, under limits: LinkSettings
  ) -> Result<RoutedAdmission, RoutedFrameRefusal> {
    let isClose = header.type == .close
    let next = routed.toResponder
    let closesAfterInFlight = isClose && routed.inFlight != nil && next < .max && header.counter == next + 1
    guard header.counter == next || closesAfterInFlight else { return .failure(.counter) }
    let charged = routed.charged.flatMap { $0.second == second ? $0.frames : nil } ?? 0
    guard charged < limits.routedFramesPerSecond else { return .failure(.rate) }
    guard routed.phase != .awaitingAccept else { return .failure(.inFlight) }
    let waits = !isClose && routed.inFlight != nil
    if waits, Int64(routed.waitingBytes + frame.count) > limits.routedSessionBytesInFlight {
      return .failure(.inFlight)
    }
    routed.charged = (second, charged + 1)
    let admitted = AdmittedRoutedFrame(
      ticket: ticket, sessionID: header.sessionID, responder: routed.responder, type: header.type,
      counter: header.counter, responseCounter: routed.toInitiator, frame: frame, second: second)
    if waits {
      routed.waiting.append(admitted)
      return .success(.queued(admitted))
    }
    if !isClose { routed.inFlight = admitted }
    return .success(.forward(admitted))
  }

  /// Settles `frame`, which ``admitRouted(_:from:)`` took, once its responder answered: whether the answer showed it
  /// `opened`, as a response frame at its ``AdmittedRoutedFrame/responseCounter`` does, or the acknowledgment of a
  /// finish or a close. A frame other than a close is no longer in flight.
  ///
  /// - One that opened is the session's activity and moves its initiator's counter past it, a request's response the
  ///   responder's too; a finish opens the session, and a close ends it. The frames waiting behind it carry a counter
  ///   passed now and are refused ``RoutedFrameRefusal/counter``, or, the session ended, ``RoutedFrameRefusal/unknown``.
  /// - One that did not open moves no counter and gives back its place in the rate; the first frame waiting behind it
  ///   is in flight now.
  ///
  /// Throws ``RoutedFrameRefusal/unknown``, and counts nothing, when the frame is no longer in flight: its session
  /// ended meanwhile.
  package func settleRouted(
    _ frame: AdmittedRoutedFrame, opened: Bool
  ) throws(RoutedFrameRefusal) -> RoutedSettlement {
    let now = self.now
    let settled = state.withLock { state -> Settled? in
      guard var routed = state.routed[frame.sessionID],
        frame.type == .close || routed.inFlight?.ticket == frame.ticket
      else { return nil }
      if frame.type != .close { routed.inFlight = nil }
      guard opened else {
        routed.giveBack(frame)
        let next = frame.type == .close ? nil : routed.forwardNext()
        state.routed[frame.sessionID] = routed
        return Settled(routed: routed, settlement: RoutedSettlement(next: next, refused: []))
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
        let refused = routed.waiting.map { RefusedRoutedFrame(frame: $0, refusal: .unknown) }
        return Settled(
          routed: routed, settlement: RoutedSettlement(next: nil, refused: refused),
          ended: [Ended(frame.sessionID, routed, .peerClosed)])
      case .finish, .response: break
      }
      let passed = routed.waiting.filter { $0.counter < routed.toResponder }
      routed.waiting.removeAll { $0.counter < routed.toResponder }
      var raises = false
      for waiting in passed {
        routed.giveBack(waiting)
        raises = refused(in: &routed, at: now) || raises
      }
      let next = routed.inFlight == nil ? routed.forwardNext() : nil
      state.routed[frame.sessionID] = routed
      let refused = passed.map { RefusedRoutedFrame(frame: $0, refusal: .counter) }
      return Settled(
        routed: routed, settlement: RoutedSettlement(next: next, refused: refused), opened: nowOpen,
        raises: raises)
    }
    guard let settled else { throw .unknown }
    if opened {
      metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(RoutedFrameResult.opened)])
    }
    for refused in settled.settlement.refused {
      if let result = refused.refusal.result {
        metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(result)])
      }
    }
    if settled.raises { raiseRoutedFramesRefused(frame.sessionID, peer: settled.routed.peer.id) }
    log(settled.ended)
    if settled.opened { countOpened(settled.routed, frame.sessionID) }
    return settled.settlement
  }

  /// What settling a frame came to, read under the lock and acted on outside it.
  private struct Settled {
    let routed: Routed
    let settlement: RoutedSettlement
    var ended: [Ended] = []
    /// Whether the frame was a finish that opened the session.
    var opened = false
    /// Whether the frames it refused raised `routed_frames_refused`.
    var raises = false
  }

  /// Counts, for the session's `routed_frames_refused`, one of `routed`'s frames refused at `now`, and answers whether
  /// that raises the alert.
  private func refused(in routed: inout Routed, at now: Int64) -> Bool {
    routed.refused(
      at: now, threshold: linkSettings.routedFramesRefusedAlertThreshold,
      window: linkSettings.routedFramesRefusedAlertWindowSeconds)
  }

  private func raiseRoutedFramesRefused(_ id: SessionID, peer: String) {
    alerts.raise(
      .routedFramesRefused,
      [
        "session_id": "\(id)", "peer": "\(peer)",
        "threshold": "\(linkSettings.routedFramesRefusedAlertThreshold)",
        "window_seconds": "\(linkSettings.routedFramesRefusedAlertWindowSeconds)",
      ])
  }

  /// Counts and logs routed session `id`, `routed`, opened by its finish.
  private func countOpened(_ routed: Routed, _ id: SessionID) {
    let elapsed = ContinuousClock.now - routed.started
    countHandshake(.opened)
    metrics.observe(MetricCatalog.handshakeSeconds, seconds: seconds(elapsed))
    publishActive()
    logger.info(
      "session_opened",
      metadata: [
        "session_id": "\(id)", "peer": "\(routed.peer.id)",
        "kind": "\(routed.peer.entry?.kind.rawValue ?? "unknown")",
        "roster_version": "\(routed.peer.rosterVersion)", "handshake_ms": "\(milliseconds(elapsed))",
      ])
  }

  // MARK: Closure

  /// Why routed session `routed` has to end at `now`: a pending one past its wait, an open one idle too long or too
  /// old, or either whose initiator's roster entry or the roster's epoch changed since its hello. An open one with a
  /// frame in flight is not idle.
  func closure(of routed: Routed, at now: Int64, under trust: RosterHolder.Trust?) -> SessionCloseReason? {
    if let openedAt = routed.openedAt {
      if routed.inFlight == nil, now - routed.lastFrameAt > settings.idleSeconds { return .idle }
      if now - openedAt > settings.maximumAgeSeconds { return .maximumAge }
    } else if now - routed.heldAt > settings.pendingSeconds {
      return .pendingExpired
    }
    return closure(of: routed.peer, under: trust)
  }
}

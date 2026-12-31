import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation
import NIOCore
import Synchronization

// The routed sessions the coordinator forwards to their gateways over the gateway links (docs/spec/session.md,
// "Routed sessions"; docs/spec/link.md). The session table checks each hello and frame from its cleartext and keeps
// what it may; this forwards what it took, unchanged, and passes the gateway's answer back.

/// The initiators waiting on the frames of routed sessions forwarded to their gateways, by the ticket the session table
/// took each frame under. Each is answered once: by what its gateway's answer settled, or what its link gave in its
/// place, or at once with `session_unknown` when its session ends first (``RoutedEnd/tickets``).
final class RoutedWaiters: Sendable {
  /// What a frame's initiator is answered: the frame to send back, none, or a Problem.
  typealias Answer = Result<Data?, APIProblem>

  /// What a frame forwarded came to.
  enum Outcome: Sendable {
    /// Its gateway answered, which settled it as its link read the answer: what its initiator is answered.
    case answered(Answer)
    /// Its link did not take it, and wrote nothing of it.
    case refused
    /// Written, and its answer lost, for this reason: no answer came within `link_exchange_seconds`, or its link
    /// closed first.
    case lost(SessionCloseReason)
    /// Its session ended before its link gave anything.
    case ended
  }

  private let waiting = Mutex<[UInt64: CheckedContinuation<Outcome, Never>]>([:])

  /// Waits for what the frame taken as `ticket` comes to: `forward` sends it, unless `isOut` says its session ended
  /// already, as one whose end was told before this waited. `forward` is given what answers the waiter with what the
  /// frame's answer settled, to call as its link reads that answer.
  func forward(
    _ ticket: UInt64, isOut: () -> Bool,
    _ forward: (_ settled: @escaping @Sendable (Answer) -> Void) -> EventLoopFuture<LinkExchangeOutcome>
  ) async -> Outcome {
    await withCheckedContinuation { continuation in
      waiting.withLock { $0[ticket] = continuation }
      guard isOut() else { return answer(ticket, .ended) }
      forward { self.answer(ticket, .answered($0)) }.whenComplete { result in
        // A link's exchange always succeeds; a failure is its event loop gone, and the link with it.
        switch (try? result.get()) ?? .abandoned {
        // Answered already, as its link read the answer.
        case .answered: break
        case .refused: self.answer(ticket, .refused)
        case .expired: self.answer(ticket, .lost(.answerLost))
        case .abandoned: self.answer(ticket, .lost(.linkClosed))
        }
      }
    }
  }

  /// Answers at once each initiator waiting on a frame of a routed session that ended.
  func ended(_ ends: [RoutedEnd]) {
    for ticket in ends.flatMap(\.tickets) { answer(ticket, .ended) }
  }

  /// Answers the waiter on `ticket` with `outcome`, the first time only.
  private func answer(_ ticket: UInt64, _ outcome: Outcome) {
    waiting.withLock { $0.removeValue(forKey: ticket) }?.resume(returning: outcome)
  }
}

extension SessionService {
  /// Whether `hello` is addressed to a routed responder, read from its header before anything of it is checked: any
  /// audience but `coordinator`. Its checks hold it to that audience, and refuse the coordinator's own roster id.
  static func isRouted(_ hello: Data) -> Bool {
    guard let audience = (try? SignedObject(parsing: hello))?.header.audience else { return false }
    return audience != SessionHandshake.audience
  }

  /// Checks routed `hello`, which arrived on `origin`, as the session table does, then forwards it unchanged on its
  /// responder's link and answers what the responder answered: its accept, or its refusal when that is a well-formed
  /// Problem. `responder_unavailable` when the responder holds no link, its link takes no more, or no answer comes
  /// within `link_exchange_seconds`, and for an answer that is neither: a 200 must hold a `session-accept` within
  /// ``acceptLimit``. The hello's link request id is recorded before it is written, so an `ended` raised meanwhile
  /// carries it.
  func openRouted(
    _ hello: Data, as identity: SessionIdentity, from origin: RequestOrigin, over links: GatewayLinks
  ) async throws(APIProblem) -> Data {
    let routed: RoutedHello
    do {
      routed = try store.openRouted(hello, as: identity.id, from: origin)
    } catch {
      throw APIProblem(error)
    }
    let id = routed.sessionID
    guard let link = links.forwarding(to: routed.responder) else {
      store.routedHelloRefused(id, reason: Reason.responderUnavailable.rawValue, checkedHere: true)
      throw .responderUnavailable
    }
    let outcome = await answer(
      of: link.exchange(.hello(origin: LinkOrigin(origin), sessionHello: hello)) { [store] requestID in
        _ = store.routedHelloForwarded(id, requestID: requestID)
      })
    guard case .answered(let reply) = outcome else {
      store.routedHelloRefused(id, reason: Reason.responderUnavailable.rawValue, checkedHere: true)
      throw .responderUnavailable
    }
    interleaving.afterLinkAnswer()
    guard reply.status != 200 || Self.isAccept(reply.body) else {
      store.routedHelloRefused(id, reason: Reason.responderUnavailable.rawValue, checkedHere: true)
      throw .responderUnavailable
    }
    if reply.status == 200 {
      // A session ended meanwhile is held no more: its finish is answered `session_unknown`, and its initiator shakes
      // hands again, as for a pending session of the coordinator's own that ended.
      _ = store.routedAccepted(id)
      return reply.body
    }
    guard let problem = RoutedProblem(reply) else {
      store.routedHelloRefused(id, reason: Reason.responderUnavailable.rawValue, checkedHere: true)
      throw .responderUnavailable
    }
    store.routedHelloRefused(id, reason: problem.reason, checkedHere: false)
    throw .routed(problem)
  }

  /// The most an accept a responder answers with may hold (docs/spec/link.md, "Size").
  static let acceptLimit = 64 << 10

  /// The most a Problem a responder answers a frame with may hold (docs/spec/link.md, "Size"): one larger is no answer
  /// the coordinator passes on, and is refused before it is decoded.
  static let problemLimit = 64 << 10

  /// Whether `body` is laid out as a `session-accept` within ``acceptLimit``: the initiator checks the rest, as only it
  /// can.
  static func isAccept(_ body: Data) -> Bool {
    body.count <= acceptLimit && (try? SignedObject(parsing: body))?.header.objectType == .sessionAccept
  }

  /// Takes `frame` of a routed session, from `origin`, and forwards it unchanged on its responder's link, answering
  /// what the responder answered: its frame, none for an acknowledged finish or close, or its refusal when that is a
  /// well-formed Problem. The session table keeps none of its bytes. Refused `frame_refused` before it is forwarded as
  /// ``SessionStore/admitRouted(_:from:)`` says, and `responder_unavailable` when the responder holds no link or its
  /// link does not take the frame. Every frame taken is settled once, as having opened
  /// only when the answer shows it did; `session_unknown`, at once, when its session ends while it waits, or ended
  /// before it was settled. A frame written whose answer is lost, past `link_exchange_seconds`, as its link closes, or
  /// as no answer the coordinator can pass on, ends its session (``SessionStore/answerLost(to:_:)``), and is answered
  /// `session_unknown`. The answer settles the frame as the link reads it, before the link reads what the responder
  /// sent after it, such as the session's `ended`.
  func exchangeRouted(
    _ frame: Data, from origin: RequestOrigin, over links: GatewayLinks
  ) async throws(APIProblem) -> Data? {
    let admitted: AdmittedRoutedFrame
    do {
      admitted = try store.admitRouted(frame, from: origin)
    } catch {
      throw APIProblem(error)
    }
    guard let link = links.forwarding(to: admitted.responder) else {
      count(.refusedUnavailable)
      try settle(admitted, opened: false)
      throw .responderUnavailable
    }
    let outcome = await waiters.forward(admitted.ticket, isOut: { store.isOut(admitted) }) { settled in
      link.exchange(.frame(frame)) { [store] _ in
        store.metrics.increment(
          MetricCatalog.routedFramesTotal, labels: [LabelValue(RoutedFrameResult.forwarded)])
      } answered: { reply in
        settled(Result { () throws(APIProblem) in try self.passBack(reply, to: admitted) })
      }
    }
    switch outcome {
    case .ended:
      // Settled with its session as it ended; settling it again finds it out no more.
      try? store.settleRouted(admitted, opened: false)
      throw .sessionUnknown
    case .refused:
      count(.refusedUnavailable)
      try settle(admitted, opened: false)
      throw .responderUnavailable
    // Written, and its answer lost: the responder may have opened it, so the session cannot go on at either end
    // (docs/spec/link.md, "Link drops"). Its initiator opens a new one.
    case .lost(let reason):
      store.answerLost(to: admitted, reason)
      throw .sessionUnknown
    case .answered(let answer):
      interleaving.afterLinkAnswer()
      return try answer.get()
    }
  }

  /// Settles `frame` by its responder's `reply` and answers what its initiator is sent, on its link's event loop as the
  /// link reads the reply: before anything the link reads after it, as the session's `ended`, is acted on. A reply
  /// showing the responder holds the session no more, its close or its `session_unknown`, ends the coordinator's copy
  /// at once, freeing its initiator's place, and is passed back all the same. The responder's `ended` may have ended
  /// the copy already, or may follow: either way it ends once. A reply that is no answer the coordinator can pass on
  /// leaves the frame's outcome unknown, as a lost answer does: the session ends as `answer_lost`, and the frame is
  /// answered `session_unknown`.
  func passBack(_ reply: LinkReply, to frame: AdmittedRoutedFrame) throws(APIProblem) -> Data? {
    let answer = Self.answer(reply, to: frame)
    if case .failure(.responderUnavailable) = answer.result {
      store.answerLost(to: frame, .answerLost)
      throw .sessionUnknown
    }
    guard let ended = answer.ended else {
      try settle(frame, opened: answer.opened)
      return try answer.result.get()
    }
    try? store.settleRouted(frame, opened: false)
    store.responderEnded(frame.sessionID, by: frame.responder, reason: ended)
    return try answer.result.get()
  }

  /// What the responder's `reply` to `frame` shows: whether the frame opened, and what its initiator is answered.
  /// The acknowledgment of a finish or a close is 204 with no body, and opened it. A request's answer of 200 holds
  /// the responder's frame: its response, which shows the request opened, or its close, for a session it ended as the
  /// request arrived, which does not; a close's answer of 200 holds the responder's close. Either must name the
  /// frame's session and carry the counter the responder's direction has reached, or the answer is
  /// `responder_unavailable`, which ``passBack(_:to:)`` takes as the answer lost. So is any answer that is not a
  /// well-formed Problem within ``problemLimit``. `ended` is the reason the responder
  /// no longer holds the session, which ends the coordinator's copy: `closed` for its close, `session_unknown` for a
  /// Problem of that reason.
  static func answer(
    _ reply: LinkReply, to frame: AdmittedRoutedFrame
  ) -> (opened: Bool, result: Result<Data?, APIProblem>, ended: String?) {
    switch reply.status {
    case 204 where (frame.type == .finish || frame.type == .close) && reply.body.isEmpty:
      return (true, .success(nil), nil)
    case 200 where frame.type == .request || frame.type == .close:
      guard let header = Frame.header(of: reply.body), header.sessionID == frame.sessionID,
        header.counter == frame.responseCounter,
        header.type == .close || (header.type == .response && frame.type == .request)
      else { return (false, .failure(.responderUnavailable), nil) }
      return header.type == .response
        ? (true, .success(reply.body), nil) : (false, .success(reply.body), LinkEndReason.closed.rawValue)
    default:
      guard reply.body.count <= problemLimit, let problem = RoutedProblem(reply) else {
        return (false, .failure(.responderUnavailable), nil)
      }
      let unknown = Reason.sessionUnknown.rawValue
      return (false, .failure(.routed(problem)), problem.reason == unknown ? unknown : nil)
    }
  }

  /// Settles `frame` as `opened`: `session_unknown` when its session ended before it was, as its initiator still
  /// waits.
  private func settle(_ frame: AdmittedRoutedFrame, opened: Bool) throws(APIProblem) {
    do {
      try store.settleRouted(frame, opened: opened)
    } catch {
      throw .sessionUnknown
    }
  }

  private func count(_ result: RoutedFrameResult) {
    store.metrics.increment(MetricCatalog.routedFramesTotal, labels: [LabelValue(result)])
  }

  /// The outcome `exchange` comes to; abandoned for a failure, which is only its link's event loop gone.
  private func answer(of exchange: EventLoopFuture<LinkExchangeOutcome>) async -> LinkExchangeOutcome {
    (try? await exchange.get()) ?? .abandoned
  }
}

extension LinkOrigin {
  init(_ origin: RequestOrigin) {
    switch origin {
    case .direct: self = .direct
    case .relay: self = .relay
    }
  }
}

extension APIProblem {
  /// As the frames of the coordinator's own sessions are answered: `frame_refused` for any refusal before the frame
  /// was forwarded, whichever check it failed.
  init(_ refusal: RoutedFrameRefusal) {
    switch refusal {
    case .malformed: self = .frame(.malformed)
    case .unknown: self = .sessionUnknown
    case .counter: self = .frame(.counterOutOfOrder)
    case .rate, .inFlight: self = .frame(.unexpectedType)
    case .overBudget(let seconds): self = .rateLimited(retryAfterSeconds: seconds)
    }
  }
}

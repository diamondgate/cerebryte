import CerebryteAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime

/// The coordinator's side of sessions (docs/spec/session.md): the responder's hint, the handshake and the frames, each
/// request a frame carries answered through its operation's own handler for the session's peer, and the routed
/// sessions forwarded to their gateways over the links they hold (RoutedSessions.swift).
final class SessionService: Sendable {
  /// Points where a test runs something of its own, to fix the order of what would otherwise race; nothing outside the
  /// tests sets one.
  struct Interleaving: Sendable {
    /// After the link's answer to a routed hello or frame reached the request waiting on it, before that request
    /// answers its initiator: the link may have read more meanwhile.
    var afterLinkAnswer: @Sendable () -> Void = {}
  }

  let store: SessionStore
  /// The gateway links routed sessions are carried on; nil where the coordinator holds none, and routes none.
  let links: GatewayLinks?
  /// The initiators waiting on routed frames: the ends `store` tells of answer them.
  let waiters: RoutedWaiters
  let interleaving: Interleaving
  private let responder: ResponderIdentity
  private let dispatcher: SessionDispatcher

  init(
    store: SessionStore, responder: ResponderIdentity, handlers: RecordedHandlers, links: GatewayLinks? = nil,
    waiters: RoutedWaiters = RoutedWaiters(), interleaving: Interleaving = Interleaving(), logger: Logger
  ) {
    self.store = store
    self.links = links
    self.waiters = waiters
    self.interleaving = interleaving
    self.responder = responder
    dispatcher = SessionDispatcher(
      handlers: handlers,
      transportRefusals: TransportRefusals(elapsed: store.elapsed, metrics: store.metrics, logger: logger),
      logger: logger)
  }

  /// Ends what a roster just adopted ends: the sessions whose peer's entry or epoch it changed, and the gateway links
  /// whose signer it no longer lets serve or gave a new identity key, with their routed sessions.
  func rosterAdopted() {
    store.sweep()
    recheckLinks()
  }

  /// Checks every gateway link held again, ending those routed sessions of a gateway whose link is closed that must end.
  @Sendable func recheckLinks() {
    links?.recheck { [store] in store.sweepRouted(to: $0) }
  }

  /// Ends `gateway`'s routed session `sessionID`, as its `ended` told, for `reason`; an `ended` for a session the
  /// coordinator does not hold, or holds for another gateway, ends nothing.
  @Sendable func responderEnded(_ gateway: String, _ sessionID: SessionID, _ reason: String) {
    store.responderEnded(sessionID, by: gateway, reason: reason)
  }

  /// The identity sessions are answered as; `session_unavailable` while there is none. A frame is taken only while
  /// there is one, as is a hello.
  func answeringIdentity() async throws(APIProblem) -> SessionIdentity {
    do {
      return try await responder.current()
    } catch {
      throw .sessionUnavailable
    }
  }

  /// Checks `hello`, which arrived on `origin`, and answers the accept; the session is `origin`'s. A hello addressed to
  /// a routed responder is forwarded to it, where the coordinator holds links.
  func open(_ hello: Data, from origin: RequestOrigin) async throws(APIProblem) -> Data {
    let identity: SessionIdentity
    do {
      identity = try await responder.current()
    } catch {
      store.refused(error.reason, afterSignature: false)
      // Refused before the table sees it, so counted here, as the table counts the refusals it makes itself.
      store.metrics.increment(MetricCatalog.handshakesTotal, labels: [LabelValue(HandshakeResult.refused)])
      throw .sessionUnavailable
    }
    if let links, Self.isRouted(hello) {
      return try await openRouted(hello, as: identity, from: origin, over: links)
    }
    do {
      return try store.open(hello, as: identity, from: origin)
    } catch {
      throw APIProblem(error)
    }
  }

  /// Refuses a frame from `origin` from its header unless it names a session held for that origin.
  func screen(_ header: Data, from origin: RequestOrigin) throws(APIProblem) {
    do {
      try store.screen(header, from: origin)
    } catch {
      throw APIProblem(error)
    }
  }

  /// Takes one frame from `origin` and answers the frame to send back; nil when there is none, after a finish or a
  /// close. A frame of a routed session is forwarded to its responder.
  func exchange(_ frame: Data, from origin: RequestOrigin) async throws(APIProblem) -> Data? {
    if let links, store.routes(frame, from: origin) {
      return try await exchangeRouted(frame, from: origin, over: links)
    }
    let outcome: FrameOutcome
    do {
      outcome = try store.receive(frame, from: origin)
    } catch {
      throw APIProblem(error)
    }
    switch outcome {
    case .opened, .closed:
      return nil
    case .ending(let close):
      return close
    case .request(let request, let exchange):
      // Answered within this request: nothing of it runs on once the frame is answered. One over the peer's budget
      // is answered in the session, which stays open.
      let response: SessionResponse
      if let wait = store.rateLimits?.charge(.request, to: exchange.peer) {
        response = SessionDispatcher.problem(.rateLimited(retryAfterSeconds: wait))
      } else if let answer = await dispatcher.answer(request, in: exchange) {
        response = answer
      } else {
        // Withdrawn: the session ends, if nothing ended it first, and the frame is answered as one of no session.
        store.abandon(exchange)
        throw APIProblem(SessionRefusal.unknown)
      }
      do {
        return try store.respond(
          response, to: exchange, fallback: SessionDispatcher.problem(.responseTooLarge))
      } catch {
        throw APIProblem(error)
      }
    }
  }
}

/// Answers a session's request through the recorded handler of the operation it names, with the session's peer as
/// the request's principal for as long as the handler runs. The handler makes every check of its operation; a signed
/// request is checked on its own signature, and the session adds nothing to it but, when its frame was recent and the
/// direct listener took its session, the evidence that its peer was alive (``SessionExchange/livenessEvidence``). It
/// runs with the session's origin as the request's (``RequestOrigin``), and refuses an operation that origin may not ask
/// before it looks at anything else of it.
///
/// A claim is withdrawn once the connection of its frame closes (``FrameConnection``), and
/// once its session ends while it waits, whatever ends it (``Withdrawal``): it then has no response, and its session
/// is abandoned. Every other operation runs to completion and is answered, whether or not anything reads the answer.
struct SessionDispatcher: Sendable {
  let handlers: RecordedHandlers
  /// Where a request its session's origin may not ask is counted and logged.
  let transportRefusals: TransportRefusals
  let logger: Logger

  /// The operations a closed connection or the end of their session withdraws: the claim long-poll.
  static let withdrawnOnDisconnect: Set<String> = ["claimJob"]

  /// Answers `request` for the session's peer, logging each read as `session_read`; nil for a request withdrawn as
  /// its connection closed or its session ended. An operation the session's origin may not ask is refused
  /// `transport_not_allowed`, ahead of `session_not_allowed`.
  func answer(_ request: SessionRequest, in exchange: SessionExchange) async -> SessionResponse? {
    guard let method = HTTPRequest.Method(request.method), let match = handlers.match(method, request.path)
    else {
      return Self.problem(.queue(.notFound))
    }
    guard match.route.admits(from: exchange.origin, inSession: true) else {
      return Self.problem(transportRefusals.refused(match.route.operation, inSession: true))
    }
    guard match.route.use != .never else { return Self.problem(.sessionNotAllowed) }
    let response: SessionResponse
    if Self.withdrawnOnDisconnect.contains(match.route.operation) {
      let withdrawable = { @Sendable () async -> SessionResponse? in
        await withdrawing(exchange.withdrawal) {
          await answer(request, method: method, to: match, in: exchange)
        }
      }
      if let connection = FrameConnection.current {
        guard let answered = try? await connection.cancelingOnClose(withdrawable) else { return nil }
        response = answered
      } else {
        guard let answered = await withdrawable() else { return nil }
        response = answered
      }
    } else {
      response = await answer(request, method: method, to: match, in: exchange)
    }
    // A read is an operation only a session carries that is not signed: a GET.
    if method == .get, match.route.use == .required {
      var metadata: Logger.Metadata = [
        "session_id": "\(exchange.sessionID)", "peer": "\(exchange.peer)",
        "operation": "\(match.route.operation)",
        "status": "\(response.status)",
      ]
      if let reason = response.reason { metadata["reason"] = "\(reason)" }
      logger.info("session_read", metadata: metadata)
    }
    return response
  }

  /// Runs `operation`, canceled once `withdrawal` is called or this task is canceled; nil when it was canceled.
  private func withdrawing(
    _ withdrawal: Withdrawal, _ operation: @escaping @Sendable () async -> SessionResponse
  ) async -> SessionResponse? {
    let running = Task { () async -> SessionResponse? in
      let response = await operation()
      return Task.isCancelled ? nil : response
    }
    withdrawal.onWithdrawal { running.cancel() }
    return await withTaskCancellationHandler {
      await running.value
    } onCancel: {
      running.cancel()
    }
  }

  private func answer(
    _ request: SessionRequest, method: HTTPRequest.Method, to match: RecordedHandlers.Match,
    in exchange: SessionExchange
  ) async -> SessionResponse {
    var fields = HTTPFields()
    if let contentType = request.contentType { fields[.contentType] = contentType }
    let http = HTTPRequest(
      method: method, scheme: nil, authority: nil, path: request.path, headerFields: fields)
    let body = request.contentType.map { _ in HTTPBody(request.body) }
    do {
      return try await RequestOrigin.$current.withValue(exchange.origin) {
        try await RequestPrincipal.$current.withValue(exchange.peer) {
          try await RequestPrincipal.$recentFrame.withValue(exchange.livenessEvidence) {
            let (response, responseBody) = try await match.handler(http, body, match.metadata)
            guard let bytes = try await Self.collect(responseBody) else {
              return Self.problem(.responseTooLarge)
            }
            return SessionResponse(
              status: response.status.code, contentType: response.headerFields[.contentType], body: bytes)
          }
        }
      }
    } catch {
      return Self.problem(.unrepresentable)
    }
  }

  /// The bytes of `body`; nil once they pass what a frame can carry.
  private static func collect(_ body: HTTPBody?) async throws -> Data? {
    var bytes = Data()
    guard let body else { return bytes }
    for try await chunk in body {
      guard bytes.count + chunk.count <= Frame.maximumPlaintextCount else { return nil }
      bytes.append(contentsOf: chunk)
    }
    return bytes
  }

  /// `problem` as the API answers it.
  static func problem(_ problem: APIProblem) -> SessionResponse {
    guard case .json(let body) = problem.response.body, let encoded = try? JSONEncoder().encode(body) else {
      return SessionResponse(status: problem.status)
    }
    return SessionResponse(
      status: problem.status, contentType: "application/json; charset=utf-8", body: encoded)
  }
}

extension SessionResponse {
  /// The problem's reason, when the response is one.
  fileprivate var reason: String? {
    guard !(200..<300).contains(status) else { return nil }
    return (try? JSONDecoder().decode(ProblemReason.self, from: body))?.reason
  }
}

private struct ProblemReason: Decodable {
  let reason: String
}

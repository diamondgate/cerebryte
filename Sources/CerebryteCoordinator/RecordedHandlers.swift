import HTTPTypes
import OpenAPIRuntime
import Synchronization

/// How an operation travels in a session: its `x-cerebryte-authz` `session` (docs/permissions.md).
enum SessionUse: String, Sendable {
  /// Only inside a session: a read, which the session's peer asks, and every signed request but the ``optional``
  /// ones. Outside a session each is refused from its route, before its body is read (``SessionRequirement``); a read
  /// is refused again for want of a reader (``RequestPrincipal``).
  case required
  /// Inside a session or outside it: the five signed requests a client sends before it can hold a session, or whose
  /// signer can hold none: the directory read, and the authority's roster, roster checkpoint, clock reset and relay
  /// admission record. Each authenticates itself either way. Through a relay, only inside a session, and the relay
  /// admission record, being `direct`, never (``SessionRoute/admits(from:inSession:)``).
  case optional
  /// Never inside a session: the session operations, enrollment and the health check.
  case never
}

/// Where an operation may be asked from: its `x-cerebryte-authz` `transport` (docs/permissions.md).
enum OperationTransport: String, Sendable {
  /// From any origin the coordinator answers on.
  case any
  /// Only on a direct connection to the coordinator, never through a relay, inside a session or outside one.
  case direct
}

/// The listener a request arrived on: the coordinator's own, or a relay's. Only the coordinator knows it, from where it
/// took the request, never from anything the request or its client says. Never sent or signed (docs/spec/session.md,
/// "Origin").
package enum RequestOrigin: Sendable {
  /// The coordinator's own listener, or a caller in its own process.
  case direct
  /// A relay, which carries what it was given and is trusted with nothing.
  case relay

  /// The origin of the request outside a session being answered, set by the ingress that took it: the direct
  /// listener's middleware (``DirectListenerMiddleware``), or a carrier in the coordinator's own process. Inside a
  /// session it is the session's origin, set by ``SessionDispatcher``. Unset anywhere nothing set it.
  @TaskLocal package static var current: RequestOrigin?

  /// ``current``, or ``relay`` where nothing set it: a request whose ingress said nothing is answered only as a relay's
  /// would be, so an ingress that forgets to set its origin fails closed.
  static var effective: RequestOrigin { current ?? .relay }
}

/// An operation of the API as a session sees it.
struct SessionRoute: Equatable, Sendable {
  let operation: String
  /// The permission its `x-cerebryte-authz` names.
  let permission: String
  let use: SessionUse
  let transport: OperationTransport

  /// Whether a request for this operation from `origin`, inside a session or outside one, may be answered for where it
  /// came from. Anything is, from the direct listener. Through a relay, only an `any` operation is, and an `optional`
  /// one only inside a session: on a relay, `optional` means `required`. Whether it may travel in a session at all is
  /// its ``use``'s to say, apart from this.
  func admits(from origin: RequestOrigin, inSession: Bool) -> Bool {
    switch (origin, transport) {
    case (.direct, _): true
    case (.relay, .direct): false
    case (.relay, .any): use != .optional || inSession
    }
  }
}

/// The generated handlers, exactly as the HTTP router was given them, by method and path template: what a session's
/// request is dispatched to, so no operation has a second copy (docs/spec/session.md, "Use").
final class RecordedHandlers: Sendable {
  typealias Handler =
    @Sendable (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (
      HTTPResponse, HTTPBody?
    )

  /// An operation's method and path template, such as `/jobs/{jobId}`.
  struct Route: Hashable, Sendable {
    let method: HTTPRequest.Method
    let path: String
  }

  /// A request's operation, its handler and the values of its path's parameters.
  struct Match: Sendable {
    let route: SessionRoute
    let handler: Handler
    let metadata: ServerRequestMetadata
  }

  private struct Recorded: Sendable {
    let route: SessionRoute
    let handler: Handler
    let segments: [Substring]
  }

  private let recorded = Mutex<[Route: Recorded]>([:])

  /// Every operation of the API by method and path template, with how it travels in a session. A test holds it equal
  /// to the spec, and an operation it does not list cannot be registered, so none is dispatched without a rule.
  static let routes: [Route: SessionRoute] = {
    func route(
      _ method: HTTPRequest.Method, _ path: String, _ operation: String, _ permission: String,
      _ use: SessionUse, _ transport: OperationTransport = .any
    ) -> (Route, SessionRoute) {
      (
        Route(method: method, path: path),
        SessionRoute(operation: operation, permission: permission, use: use, transport: transport)
      )
    }
    return Dictionary(
      uniqueKeysWithValues: [
        route(.get, "/health", "getHealth", "public", .never),
        route(.post, "/jobs", "submitJob", "jobs.submit", .required),
        route(.get, "/jobs", "listJobs", "jobs.status.read", .required),
        route(.get, "/jobs/{jobId}", "getJob", "jobs.status.read", .required),
        route(.post, "/jobs/{jobId}/cancel", "cancelJob", "jobs.cancel", .required),
        route(.post, "/attempts/claim", "claimJob", "node.jobs.run", .required),
        route(.post, "/jobs/{jobId}/attempts/{attempt}/start", "startAttempt", "node.jobs.run", .required),
        route(
          .post, "/jobs/{jobId}/attempts/{attempt}/result", "reportAttemptResult", "node.results.report",
          .required),
        route(.post, "/nodes/heartbeat", "reportHeartbeat", "node.heartbeat", .required),
        route(.put, "/nodes/metrics", "reportNodeMetrics", "node.heartbeat", .required),
        route(.get, "/scheduling/tuning", "getSchedulingTuning", "policy.read", .required),
        route(.put, "/scheduling/tuning", "setSchedulingTuning", "schedule.tuning.write", .required),
        route(.post, "/directory", "readDirectory", "roster.read", .optional),
        route(.put, "/roster", "publishRoster", "roster-signers", .optional),
        route(.put, "/roster/checkpoint", "publishRosterCheckpoint", "roster-signers", .optional),
        route(.put, "/relay/admission", "publishRelayAdmission", "roster-signers", .optional, .direct),
        route(.put, "/prekeys", "publishPrekey", "prekey-signers", .required),
        route(.get, "/enrollment/authority", "getEnrollmentAuthority", "public", .never, .direct),
        route(.put, "/enrollment/authority", "publishEnrollmentPrekey", "roster-signers", .never, .direct),
        route(.put, "/enrollment/tokens/{tokenId}", "openEnrollmentToken", "roster-signers", .never, .direct),
        route(.post, "/enrollment/requests", "submitEnrollmentRequest", "public", .never, .direct),
        route(
          .post, "/enrollment/requests/pending", "listPendingEnrollmentRequests", "roster-signers", .never,
          .direct),
        route(
          .put, "/enrollment/requests/{requestId}/response", "storeEnrollmentResponse", "roster-signers",
          .never, .direct),
        route(
          .get, "/enrollment/requests/{requestId}/response", "getEnrollmentResponse", "public", .never,
          .direct),
        route(.get, "/sessions/responder", "getSessionResponder", "public", .never),
        route(.post, "/sessions", "openSession", "handshake-signers", .never),
        route(.post, "/sessions/frames", "exchangeSessionFrame", "session-peer", .never),
        route(.get, "/metrics", "getMetrics", "metrics.read", .required),
        route(.get, "/metrics/text", "getMetricsText", "metrics.read", .required),
        route(.get, "/nodes/{nodeId}/metrics-report", "getNodeMetricsReport", "metrics.read", .required),
        route(.put, "/nodes/{nodeId}/clock-reset", "publishClockReset", "roster-signers", .optional),
      ])
  }()

  /// Records `handler` for `route`, refused when ``routes`` does not list it.
  func record(_ handler: @escaping Handler, for route: Route) throws(UnlistedOperation) {
    guard let session = Self.routes[route] else { throw UnlistedOperation(route: route) }
    let recorded = Recorded(route: session, handler: handler, segments: Self.segments(of: route.path))
    self.recorded.withLock { $0[route] = recorded }
  }

  /// The operation `method` and `path` name: the path, without its query, matched segment by segment against each
  /// template, a `{name}` segment taking any one segment as that parameter, as the HTTP router does. A segment
  /// matched exactly wins over a parameter. Nil when no operation is registered there.
  func match(_ method: HTTPRequest.Method, _ path: String) -> Match? {
    let segments = Self.segments(of: String(path.prefix { $0 != "?" }))
    let candidates = recorded.withLock { recorded in
      recorded.filter { $0.key.method == method && $0.value.segments.count == segments.count }.map(\.value)
    }
    var best: (recorded: Recorded, parameters: [String: Substring], exact: Int)?
    for candidate in candidates {
      guard let (parameters, exact) = Self.parameters(of: segments, in: candidate.segments) else { continue }
      if exact > best?.exact ?? -1 { best = (candidate, parameters, exact) }
    }
    return best.map {
      Match(
        route: $0.recorded.route, handler: $0.recorded.handler, metadata: .init(pathParameters: $0.parameters)
      )
    }
  }

  private static func segments(of path: String) -> [Substring] {
    path.split(separator: "/", omittingEmptySubsequences: false)
  }

  /// The parameters `segments` give `template`, and how many segments matched exactly; nil when they do not match.
  private static func parameters(
    of segments: [Substring], in template: [Substring]
  ) -> (parameters: [String: Substring], exact: Int)? {
    var parameters: [String: Substring] = [:]
    var exact = 0
    for (segment, pattern) in zip(segments, template) {
      if pattern.hasPrefix("{"), pattern.hasSuffix("}") {
        guard !segment.isEmpty else { return nil }
        parameters[String(pattern.dropFirst().dropLast())] = segment
      } else {
        guard segment == pattern else { return nil }
        exact += 1
      }
    }
    return (parameters, exact)
  }
}

/// An operation registered that ``RecordedHandlers/routes`` does not list: a build defect, refused at start.
struct UnlistedOperation: Error, CustomStringConvertible {
  let route: RecordedHandlers.Route

  var description: String { "\(route.method) \(route.path) has no session rule" }
}

/// Registers each handler with `transport`, the HTTP router, and records it as it was given.
struct RecordingTransport: ServerTransport {
  let transport: any ServerTransport
  let recorded: RecordedHandlers

  func register(
    _ handler:
      @Sendable @escaping (HTTPRequest, HTTPBody?, ServerRequestMetadata) async throws -> (
        HTTPResponse, HTTPBody?
      ),
    method: HTTPRequest.Method, path: String
  ) throws {
    try recorded.record(handler, for: RecordedHandlers.Route(method: method, path: path))
    try transport.register(handler, method: method, path: path)
  }
}

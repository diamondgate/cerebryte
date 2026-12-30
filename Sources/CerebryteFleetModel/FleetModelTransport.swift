import CerebryteAgent
import CerebryteGatewayAPI
import Foundation
import OpenAPIRuntime
import Synchronization

/// Opens sessions with the fleet's model gateway, each carrying the generated client's requests to it
/// (docs/spec/session.md, "Routed sessions").
public protocol GatewaySessionOpener: Sendable {
  /// A new session with the gateway. It carries one exchange at a time.
  func open() async throws -> any ClientTransport
}

/// Signs model requests (docs/spec/gateway.md, "The model request").
public protocol ModelStartSigner: Sendable {
  /// The start body for the provider request `body` on `route`, costing at most `maxCost` millionths of a USD:
  /// `long(SignedObject) || Salt || Body` (docs/spec/gateway.md, "The start body"), its salt drawn fresh for each call.
  func startBody(route: String, body: Data, maxCost: Int64) async throws -> Data
}

/// Sends a provider request through the fleet's model gateway (docs/spec/gateway.md, "Model requests"), in place of
/// the provider's own HTTPS endpoint, so that no provider credential is on the Mac: each send is a new signed start,
/// whose reply is read back as the provider's stream, with the provider's status and headers.
///
/// No header of the request is sent: its `anthropic-version` and `anthropic-beta` go in the start's query, and the
/// rest, a credential among them, are dropped. The request must keep its route's bounds, the route being the listed
/// one of its `model`, or it is refused before anything is signed. Starts, cancels and the route listing go through
/// one control session; each reply is read through a session of its own, since a read waits, so a cancel never
/// waits behind one.
///
/// A start the gateway refuses ends the request, as ``FinalProviderError``, except a `rate_limited`, started again
/// once after 2 s, an `unknown_route`, started again once on the routes listed again, and what says the gateway
/// could not be reached, thrown as ``ProviderError/unreachable``, which the provider sends again. A read session
/// that fails or ends is opened again, after 1 s, then 2 s, then 4 s, and the read goes on from its offset, until
/// three reopens in a row fail. A reply that ends short of its length, or with no length, ends its lines with ``ProviderError/streamEnded``.
/// Canceling the task that sends, or that reads the lines, cancels the request at the gateway.
public final class FleetModelTransport: ModelTransport {
  /// How long a `rate_limited` start waits before it is started once more.
  static let rateLimitedWait: Duration = .seconds(2)

  private let sessions: any GatewaySessionOpener
  private let signer: any ModelStartSigner
  private let clock: any Clock<Duration>
  private let control: GatewaySession
  private let listed = Mutex<[GatewayRoute]?>(nil)

  public init(
    sessions: any GatewaySessionOpener, signer: any ModelStartSigner,
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.sessions = sessions
    self.signer = signer
    self.clock = clock
    control = GatewaySession(sessions)
  }

  public func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
    let asked = try ProviderRequest(request)
    var refetched = false
    var route = try await self.route(for: asked, refetched: &refetched)
    var rateLimited = false
    while true {
      let reservation = route.reservation(forBodyOf: asked.body.count)
      let body = try await signer.startBody(route: route.name, body: asked.body, maxCost: reservation)
      switch try await start(body, asked) {
      case .started(let id):
        let reading = GatewaySession(sessions)
        return try await Reply(id: id, reading: reading, control: control, clock: clock).response()
      case .rateLimited where !rateLimited:
        rateLimited = true
        try await clock.sleep(for: Self.rateLimitedWait)
      case .unknownRoute where !refetched:
        refetched = true
        listed.withLock { $0 = nil }
        route = try await self.route(for: asked, refetched: &refetched)
      case .rateLimited:
        throw FinalProviderError(.rateLimited)
      case .unknownRoute:
        throw FinalProviderError(.badRequest("invalid_body unknown_route"))
      }
    }
  }

  /// The listed route of the request's `model`, listed again once when none is, and checked against its bounds.
  private func route(for request: ProviderRequest, refetched: inout Bool) async throws -> GatewayRoute {
    var routes = try await self.routes()
    if !routes.contains(where: { $0.model == request.model }), !refetched {
      refetched = true
      listed.withLock { $0 = nil }
      routes = try await self.routes()
    }
    guard let route = routes.first(where: { $0.model == request.model }) else {
      throw FinalProviderError(.badRequest("no_route_for_model"))
    }
    if let broken = route.brokenBound(by: request) { throw FinalProviderError(.badRequest(broken)) }
    return route
  }

  /// The routes the gateway lists for this device, listed once and kept.
  private func routes() async throws -> [GatewayRoute] {
    if let routes = listed.withLock({ $0 }) { return routes }
    let answer = try await control.exchange { try await $0.listModelRoutes() }
    let routes: [GatewayRoute]
    switch answer {
    case .ok(let ok): routes = try ok.body.json.routes.compactMap(GatewayRoute.init)
    case .forbidden(let problem): throw try Refusal(status: 403, problem).error
    case .serviceUnavailable(let problem): throw try Refusal(status: 503, problem).error
    case .default(let status, let problem): throw try Refusal(status: status, problem).error
    }
    listed.withLock { $0 = routes }
    return routes
  }

  private enum Started {
    case started(String)
    case rateLimited
    case unknownRoute
  }

  private func start(_ body: Data, _ request: ProviderRequest) async throws -> Started {
    let query = Operations.startModelRequest.Input.Query(
      version: request.version, beta: request.betas.isEmpty ? nil : request.betas)
    let answer = try await control.exchange { client in
      try await client.startModelRequest(
        query: query, body: .application_vnd_period_cerebryte_period_model_hyphen_start(HTTPBody(body)))
    }
    switch answer {
    case .accepted(let accepted):
      return .started(try accepted.body.json.request_id)
    case .default(let status, let problem):
      let refusal = try Refusal(status: status, problem)
      switch (refusal.reason, refusal.detailToken) {
      case ("rate_limited", _): return .rateLimited
      case ("invalid_body", "unknown_route"): return .unknownRoute
      default: throw refusal.error
      }
    }
  }
}

/// A refusal the gateway answered with a `Problem` (docs/spec/gateway.md, "Reasons"), and what it ends a request as.
struct Refusal {
  let status: Int
  let reason: String
  /// The first word of its `detail`, the stable token of the rule a body broke; nil when it has none of the form
  /// a detail's token takes. The rest of a detail names what the request held, and is not kept.
  let detailToken: String?
  let problem: Components.Schemas.Problem

  init(status: Int, _ response: Components.Responses.Problem) throws {
    problem = try response.body.json
    self.status = status
    reason = problem.reason
    detailToken = problem.detail.flatMap { detail in
      let token = detail.prefix { $0 != " " }
      let allowed = token.utf8.allSatisfy { byte in
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || byte == UInt8(ascii: "_")
      }
      return (1...64).contains(token.utf8.count) && allowed ? String(token) : nil
    }
  }

  /// What the request ends as. Only a refusal that says the gateway is out of reach for now, a 503, is sent again:
  /// every other is final. A refused credential is never a 401, since this side holds no credential to replace.
  var error: any Error {
    switch reason {
    case "quota_exceeded":
      guard let budget = problem.budget, let resetsAt = problem.resets_at else {
        return FinalProviderError(.badRequest(reason))
      }
      return FinalProviderError(
        .budgetExhausted(budget: budget, resetsAt: Date(timeIntervalSince1970: TimeInterval(resetsAt))))
    case "rate_limited": return FinalProviderError(.rateLimited)
    case "over_capacity": return FinalProviderError(.overloaded)
    case "max_cost_exceeded": return FinalProviderError(.badRequest("max cost exceeded"))
    case "credential_refused": return FinalProviderError(.unauthorized)
    case _ where status == 503: return ProviderError.unreachable
    default:
      return FinalProviderError(.badRequest([reason, detailToken].compactMap { $0 }.joined(separator: " ")))
    }
  }
}

/// A session with the gateway that carries one exchange at a time, opened as it is first needed, and again after an
/// exchange through it failed, since a session that failed or ended carries nothing more.
actor GatewaySession {
  private let opener: any GatewaySessionOpener
  /// Any URL: the session, not the URL, names the gateway.
  private static let serverURL: URL = {
    guard let url = URL(string: "https://gateway.invalid") else { preconditionFailure("the URL is valid") }
    return url
  }()
  private var client: Client?
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(_ opener: any GatewaySessionOpener) { self.opener = opener }

  func exchange<Output: Sendable>(_ body: @Sendable (Client) async throws -> Output) async throws -> Output {
    if busy { await withCheckedContinuation { waiting.append($0) } }
    busy = true
    defer {
      if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
    // A task canceled while it waited for its turn sends nothing.
    try Task.checkCancellation()
    let client: Client
    if let open = self.client {
      client = open
    } else {
      do {
        client = Client(serverURL: Self.serverURL, transport: try await opener.open())
      } catch {
        if Task.isCancelled { throw CancellationError() }
        throw ProviderError.unreachable
      }
      self.client = client
    }
    do {
      return try await body(client)
    } catch {
      self.client = nil
      // The client's own error describes the request, its body among them, so none of it goes further.
      if Task.isCancelled { throw CancellationError() }
      throw ProviderError.unreachable
    }
  }
}

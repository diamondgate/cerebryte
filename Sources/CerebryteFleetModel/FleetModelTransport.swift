import CerebryteAgent
import CerebryteGatewayAPI
import CerebryteProtocol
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
  /// The start body for the provider request `body` on `route`, costing at most `maxCost` millionths of a USD, with
  /// when its object expires.
  func startBody(route: String, body: Data, maxCost: Int64) async throws -> ModelStartBody
}

/// A signed start body: `long(SignedObject) || Salt || Body` (docs/spec/gateway.md, "The start body"), its salt drawn
/// fresh for each, and when its object expires.
public struct ModelStartBody: Sendable {
  public var body: Data
  public var expiresAt: Date

  public init(body: Data, expiresAt: Date) {
    self.body = body
    self.expiresAt = expiresAt
  }
}

/// Sends a provider request through the fleet's model gateway (docs/spec/gateway.md, "Model requests"), in place of
/// the provider's own HTTPS endpoint, so that no provider credential is on the Mac: each send is a signed start,
/// whose reply is read back as the provider's stream, with the provider's status and headers.
///
/// No header of the request is sent: its `anthropic-version` and `anthropic-beta` go in the start's query, and the
/// rest, a credential among them, are dropped. The request is shaped to its route, the listed one of its `model`,
/// before it is signed, and its bytes never change after: a `max_tokens` above the route's is lowered to it, an
/// effort the route does not allow becomes the nearest it does, or is dropped on a route that lists none, and on a
/// route without `fallbacks` the ask for the provider's fallback is dropped. A changed effort or a dropped fallback
/// is told, as a ``RequestAdjustment``, before the start is sent, and not again for its resends. A version or
/// another beta the route does not allow, a `max_tokens` missing or below 1, or an effort with no nearest the route
/// allows, is refused before anything is signed. Starts, cancels and the route listing go through one control
/// session; each reply is read through a session of its own, since a read waits, so a cancel never waits behind
/// one.
///
/// A start is signed once, and its bytes are sent again, never signed again, while the gateway may have carried
/// them out (docs/spec/gateway.md, "Repeats"): after its session failed, or after a refusal the gateway makes before
/// it looks for a repeat, or an `over_capacity`, which another copy may commit after. A start not yet handed to its
/// session when its send is canceled is never sent. Once a start may have been
/// carried out, or its id is known, a request that does not end with the provider's reply ends as
/// ``ProviderError/outcomeUnknown``, so that no route sends it again as a new start, and one given up with no id
/// known, its resends run out or a refusal ending it, is sent again in the background to learn its id and cancel
/// it. A `rate_limited` sends the same bytes
/// again once,
/// after 2 s, and an `over_capacity` after 1 s, then 2 s, then 4 s, as does a failed session. A start is signed
/// again only after a refusal that says no copy of it was carried out and that the routes may have changed: an
/// `unknown_route`, a `max_cost_exceeded` or a broken bound, shaped and started again once on the routes listed
/// again. No copy
/// is handed to a session with less than 5 s left before its object expires, by the signer's word.
///
/// A read session that fails or ends is opened again, after the same waits, and the read goes on from its offset,
/// until three reopens in a row fail. A reply that ends short of its length, or with no length, ends its lines with
/// ``ProviderError/streamEnded``. Canceling the task that sends, or that reads the lines, cancels the request at the
/// gateway: a start already sent is let finish, and its id, or the id a resend of the same bytes learns, canceled.
public final class FleetModelTransport: ModelTransport {
  /// How long a `rate_limited` start waits before it is started once more.
  static let rateLimitedWait: Duration = .seconds(2)
  /// The longest a signed start may be sent for: its object's longest lifetime.
  static let lifetime: Duration = .seconds(ModelRequestObject.maximumLifetime)
  /// No copy of a start is handed to a session with less than this left before its object expires, so that none
  /// reaches the gateway expired.
  static let sendMargin: Duration = .seconds(5)

  private let sessions: any GatewaySessionOpener
  private let signer: any ModelStartSigner
  private let clock: any Clock<Duration>
  private let control: GatewaySession
  private let onAdjustment: @Sendable (RequestAdjustment) -> Void
  /// The routes the gateway listed, with the control session that listed them.
  private let listed = Mutex<(routes: [GatewayRoute], session: Int)?>(nil)

  /// `onAdjustment` is told what shaping changed of a request, once for each start signed with a change.
  public init(
    sessions: any GatewaySessionOpener, signer: any ModelStartSigner,
    clock: any Clock<Duration> = ContinuousClock(),
    onAdjustment: @escaping @Sendable (RequestAdjustment) -> Void = { _ in }
  ) {
    self.sessions = sessions
    self.signer = signer
    self.clock = clock
    self.onAdjustment = onAdjustment
    control = GatewaySession(sessions)
  }

  public func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
    let asked = try ProviderRequest(request)
    var listedAgain = false
    var route = try await self.route(for: asked, listedAgain: &listedAgain)
    while true {
      let shaped = try route.shaped(asked)
      var start = try await sign(shaped, on: route)
      if let adjustment = shaped.adjustment { onAdjustment(adjustment) }
      switch try await run(&start) {
      case .started(let id):
        let reading = GatewaySession(sessions)
        return try await Reply(id: id, reading: reading, control: control, clock: clock).response()
      case .refused(let refusal) where refusal.asksForTheRoutes && !listedAgain:
        listedAgain = true
        listed.withLock { $0 = nil }
        route = try await self.route(for: asked, listedAgain: &listedAgain)
      case .refused(let refusal):
        throw refusal.error
      }
    }
  }

  /// The listed route of the request's `model`, listed again once when none is.
  private func route(for request: ProviderRequest, listedAgain: inout Bool) async throws -> GatewayRoute {
    var routes = try await self.routes()
    if !routes.contains(where: { $0.model == request.model }), !listedAgain {
      listedAgain = true
      listed.withLock { $0 = nil }
      routes = try await self.routes()
    }
    guard let route = routes.first(where: { $0.model == request.model }) else {
      throw FinalProviderError(.badRequest("no_route_for_model"))
    }
    return route
  }

  /// The routes the gateway lists for this device, kept while the control session that listed them stays open.
  private func routes() async throws -> [GatewayRoute] {
    let open = await control.open
    if let listed = listed.withLock({ $0 }), listed.session == open { return listed.routes }
    let answered: GatewaySession.Answered<Operations.listModelRoutes.Output>
    switch await control.attempt({ try await $0.listModelRoutes() }) {
    case .success(let answer): answered = answer
    case .failure(.canceled): throw CancellationError()
    case .failure: throw ProviderError.unreachable
    }
    let routes: [GatewayRoute]
    switch answered.output {
    case .ok(let ok): routes = try ok.body.json.routes.compactMap(GatewayRoute.init)
    case .forbidden(let problem): throw try Refusal(status: 403, problem).error
    case .serviceUnavailable(let problem): throw try Refusal(status: 503, problem).error
    case .default(let status, let problem): throw try Refusal(status: status, problem).error
    }
    listed.withLock { $0 = (routes, answered.session) }
    return routes
  }

  /// A start of the shaped `request` on `route`, for the gateway's reservation. One too large for a start body is
  /// refused, unsent.
  private func sign(_ request: ShapedRequest, on route: GatewayRoute) async throws -> SignedStart {
    let reservation = route.reservation(forBodyOf: request.body.count)
    let signed = try await signer.startBody(route: route.name, body: request.body, maxCost: reservation)
    // From here the time left is counted on the transport's clock.
    let age = clock.stopwatch()
    let lifetime = min(Self.lifetime, .seconds(signed.expiresAt.timeIntervalSinceNow))
    guard signed.body.count <= ModelRequestObject.maximumStartSize else {
      throw FinalProviderError(.badRequest("body_too_large"))
    }
    let query = Operations.startModelRequest.Input.Query(
      version: request.version, beta: request.betas.isEmpty ? nil : request.betas)
    return SignedStart(body: signed.body, query: query, lifetime: lifetime, age: age)
  }

  private enum Started {
    case started(String)
    /// A refusal that says no copy of the start was carried out.
    case refused(Refusal)
  }

  /// Sends `start` until the gateway gives its id, or refuses it in a way that says no copy was carried out.
  private func run(_ start: inout SignedStart) async throws -> Started {
    while true {
      if Task.isCancelled { throw canceled(start) }
      let withdrawn = Withdrawal()
      let answer = await withTaskCancellationHandler {
        await exchange(start, unless: withdrawn)
      } onCancel: {
        withdrawn.withdraw()
      }
      if Task.isCancelled {
        if case .success(.accepted(let id)) = answer {
          cancel(id)
          throw CancellationError()
        }
        if case .failure(.outcomeUnknown) = answer { start.mayHaveCommitted = true }
        throw canceled(start)
      }
      switch answer {
      case .success(.accepted(let id)):
        return .started(id)
      case .success(.refused(let status, let problem)):
        let refusal = try Refusal(status: status, problem)
        if start.mayHaveCommitted, !refusal.settles {
          guard refusal.mayPass else { throw gaveUp(start) }
          try await backOff(&start)
          continue
        }
        start.mayHaveCommitted = false
        switch refusal.reason {
        case "over_capacity":
          try await backOff(&start, then: FinalProviderError(.overloaded))
        case "rate_limited" where start.mayBeSentAgainForARateLimit:
          start.wasRateLimited = true
          do {
            try await clock.sleep(for: Self.rateLimitedWait)
          } catch {
            throw canceled(start)
          }
        default:
          return .refused(refusal)
        }
      case .failure(.outcomeUnknown):
        start.mayHaveCommitted = true
        try await backOff(&start)
      case .failure:
        // Nothing of this copy left, so only an earlier copy may have been carried out.
        try await backOff(&start)
      }
    }
  }

  /// Waits before `start` is sent again. When no resend is left within its lifetime, it throws `exhausted`, or,
  /// once a copy may have been carried out, gives the start up.
  private func backOff(
    _ start: inout SignedStart, then exhausted: any Error = ProviderError.unreachable
  ) async throws {
    guard let wait = start.nextWait else {
      guard start.mayHaveCommitted else { throw exhausted }
      throw gaveUp(start)
    }
    do {
      try await clock.sleep(for: wait)
    } catch {
      throw canceled(start)
    }
    start.resends += 1
  }

  /// A send canceled: a start that may have been carried out is sent again, in a task of its own, to learn its id,
  /// and canceled.
  private func canceled(_ start: SignedStart) -> CancellationError {
    if start.mayHaveCommitted { Task { await learnAndCancel(start) } }
    return CancellationError()
  }

  /// A start that may have been carried out, given up: it is sent again, in a task of its own, to learn its id, and
  /// canceled. The request may have started, so no route sends it again.
  private func gaveUp(_ start: SignedStart) -> ProviderError {
    Task { await learnAndCancel(start) }
    return .outcomeUnknown
  }

  /// Best effort, with resends of its own, however many the send used, within the start's lifetime.
  private func learnAndCancel(_ start: SignedStart) async {
    var start = start
    start.resends = 0
    while let wait = start.nextWait {
      try? await clock.sleep(for: wait)
      start.resends += 1
      switch await exchange(start, unless: Withdrawal()) {
      case .success(.accepted(let id)):
        cancel(id)
        return
      case .success(.refused(let status, let problem)):
        if (try? Refusal(status: status, problem))?.settles ?? false { return }
      case .failure:
        continue
      }
    }
  }

  /// One exchange of `start`, in a task of its own, so that a cancel does not cut off what may already have left.
  /// It is withheld, sending nothing, when its turn on the control session comes after it was withdrawn, or with
  /// too little of its lifetime left.
  private func exchange(
    _ start: SignedStart, unless withdrawn: Withdrawal
  ) async -> Result<StartAnswer, GatewaySession.Failure> {
    let control = control
    let answer = await Task {
      await control.attempt(
        sendingIf: { !withdrawn.isWithdrawn && start.timeLeft >= FleetModelTransport.sendMargin }
      ) { client in
        try await client.startModelRequest(
          query: start.query,
          body: .application_vnd_period_cerebryte_period_model_hyphen_start(HTTPBody(start.body)))
      }
    }.value
    return answer.flatMap { answered in
      switch answered.output {
      case .accepted(let accepted):
        // A 202 says that the start was carried out: without its id, what it started is unknown.
        guard let id = try? accepted.body.json.request_id, Self.isRequestID(id) else {
          return .failure(.outcomeUnknown)
        }
        return .success(.accepted(id))
      case .default(let status, let problem):
        return .success(.refused(status: status, problem))
      }
    }
  }

  /// Whether `id` is a request's id as the gateway gives it: a UUID in lowercase (docs/spec/gateway.md, "Model
  /// requests"). No other id is read, canceled or put in a path.
  private static func isRequestID(_ id: String) -> Bool {
    UUID(uuidString: id)?.uuidString.lowercased() == id
  }

  /// A start's answer: the id of the request it started, or a refusal.
  private enum StartAnswer {
    case accepted(String)
    case refused(status: Int, Components.Responses.Problem)
  }

  /// Best effort: a cancel that fails leaves the request to end on its own.
  private func cancel(_ id: String) {
    let control = control
    Task {
      _ = try? await control.exchange { client in
        try await client.cancelModelRequest(path: .init(request_id: id))
      }
    }
  }
}

/// A start not to be sent, set from another task.
final class Withdrawal: Sendable {
  private let state = Mutex(false)

  var isWithdrawn: Bool { state.withLock { $0 } }

  func withdraw() { state.withLock { $0 = true } }
}

/// A signed start body, as it is sent and sent again.
struct SignedStart: Sendable {
  let body: Data
  let query: Operations.startModelRequest.Input.Query
  /// How long its object had left when it was signed.
  let lifetime: Duration
  /// How long ago it was signed.
  let age: Stopwatch
  var resends = 0
  /// Whether a copy of it may have been carried out: one whose bytes may have left with no answer back since.
  var mayHaveCommitted = false
  /// Whether it was refused `rate_limited` and sent again for it.
  var wasRateLimited = false

  /// How long its object has left.
  var timeLeft: Duration { lifetime - age.elapsed() }

  /// Whether it may be sent again for a `rate_limited`: once, and within its lifetime.
  var mayBeSentAgainForARateLimit: Bool {
    !wasRateLimited && timeLeft - FleetModelTransport.rateLimitedWait >= FleetModelTransport.sendMargin
  }

  /// The wait before the next resend; nil when none is left, or the resend would go too near its expiry.
  var nextWait: Duration? {
    guard resends < Reply.backoff.count else { return nil }
    let wait = Reply.backoff[resends]
    return timeLeft - wait >= FleetModelTransport.sendMargin ? wait : nil
  }
}

/// The time since it was made, on the clock that made it.
struct Stopwatch: Sendable {
  let elapsed: @Sendable () -> Duration
}

extension Clock where Duration == Swift.Duration {
  func stopwatch() -> Stopwatch {
    let start = now
    return Stopwatch { start.duration(to: now) }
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

  /// The detail tokens of a provider request that breaks a bound its route's listing names
  /// (docs/spec/gateway.md, "The provider request"), or names a route the gateway no longer serves as listed.
  static let routeTokens: Set = [
    "unknown_route", "model_not_route", "version_not_allowed", "beta_not_allowed", "fallbacks_not_allowed",
    "max_tokens_out_of_range", "effort_not_allowed",
  ]
  /// The refusals the gateway makes only once it looked for a repeat (docs/spec/gateway.md, "Starting", steps 5 to
  /// 10), so that one of a copy says that no copy was carried out. A `rate_limited` may be the session's own request
  /// budget, refused before that, so it is not among them.
  /// An `over_capacity` is not among them either: it depends on what runs at that moment, so a copy still being
  /// checked may commit after it.
  static let settlingReasons: Set = ["invalid_body", "max_cost_exceeded", "quota_exceeded"]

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

  /// Whether it says that no copy of the start it refused was carried out.
  var settles: Bool { Self.settlingReasons.contains(reason) }

  /// Whether the same start may pass if it is sent again soon: a 503, a `rate_limited` or an `over_capacity`.
  var mayPass: Bool {
    status == 503 || (status == 429 && reason == "rate_limited")
      || (status == 409 && reason == "over_capacity")
  }

  /// Whether the routes may have changed since they were listed, so that a start signed on them again may pass.
  var asksForTheRoutes: Bool {
    reason == "max_cost_exceeded"
      || (reason == "invalid_body" && detailToken.map(Self.routeTokens.contains) == true)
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
  /// How an exchange failed: before anything of it was handed to a session, or after, when the gateway may have
  /// carried it out; in a task canceled before it was sent; or withheld, unsent, by its own condition.
  enum Failure: Error {
    case notSent
    case outcomeUnknown
    case canceled
    case withheld
  }

  /// An exchange's answer, with the session, counted from 1, that answered it.
  struct Answered<Output: Sendable>: Sendable {
    let output: Output
    let session: Int
  }

  private let opener: any GatewaySessionOpener
  /// Any URL: the session, not the URL, names the gateway.
  private static let serverURL: URL = {
    guard let url = URL(string: "https://gateway.invalid") else { preconditionFailure("the URL is valid") }
    return url
  }()
  private var client: Client?
  private var opened = 0
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(_ opener: any GatewaySessionOpener) { self.opener = opener }

  /// The session open now, counted from 1; nil when none is.
  var open: Int? { client == nil ? nil : opened }

  /// An exchange through the session, unreachable when it failed. The client's own error describes the request,
  /// its body among them, so none of it goes further.
  func exchange<Output: Sendable>(_ body: @Sendable (Client) async throws -> Output) async throws -> Output {
    let result = await attempt(body)
    if Task.isCancelled { throw CancellationError() }
    switch result {
    case .success(let answered): return answered.output
    case .failure(.canceled): throw CancellationError()
    case .failure: throw ProviderError.unreachable
    }
  }

  /// An exchange through the session, sent only if `mayStillSend` holds once its turn came.
  func attempt<Output: Sendable>(
    sendingIf mayStillSend: @Sendable () -> Bool = { true },
    _ body: @Sendable (Client) async throws -> Output
  ) async -> Result<Answered<Output>, Failure> {
    if busy { await withCheckedContinuation { waiting.append($0) } }
    busy = true
    defer {
      if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
    // A task canceled while it waited for its turn sends nothing.
    guard !Task.isCancelled else { return .failure(.canceled) }
    guard mayStillSend() else { return .failure(.withheld) }
    let client: Client
    if let open = self.client {
      client = open
    } else {
      guard let transport = try? await opener.open() else {
        return .failure(Task.isCancelled ? .canceled : .notSent)
      }
      client = Client(serverURL: Self.serverURL, transport: transport)
      self.client = client
      opened += 1
      // An open can take long: a cancel, or a condition that stopped holding, meanwhile still keeps it unsent.
      guard !Task.isCancelled else { return .failure(.canceled) }
      guard mayStillSend() else { return .failure(.withheld) }
    }
    do {
      return .success(Answered(output: try await body(client), session: opened))
    } catch {
      self.client = nil
      return .failure(.outcomeUnknown)
    }
  }
}

import CerebryteFleetModel
import CerebryteGatewayAPI
import CerebryteProtocol
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization

// Nothing here reaches a network, a key or a gateway: the gateway is a script, and a start is signed by no one.

/// What the fake gateway saw of one call.
struct GatewayCall: Sendable {
  let session: Int
  let operation: String
  let path: String
  let headers: HTTPFields
  let body: Data

  /// The query's values named `name`, in order.
  func query(_ name: String) -> [String] {
    URLComponents(string: path)?.queryItems?.filter { $0.name == name }.compactMap(\.value) ?? []
  }
}

/// How the fake gateway answers one call.
enum GatewayAnswer: Sendable {
  case routes([Components.Schemas.ModelRoute])
  case started(String)
  /// A 202 whose body holds no request id that decodes.
  case startedWithoutAnID
  case stream(Components.Schemas.ModelStream)
  case canceled
  case problem(Int, Components.Schemas.Problem)
  /// The call's session fails, and every call through it after.
  case fail
  /// A read that answers only once a cancel has come, through another session.
  case holdUntilCanceled(Components.Schemas.ModelStream)
  /// The answer, once the gate is opened.
  indirect case gated(Gate, GatewayAnswer)
  /// The answer, once the clock was moved on, as by a call that took that long.
  indirect case advancing(RecordingClock, Duration, GatewayAnswer)
}

/// Request ids as the gateway gives them: lowercase UUIDs.
enum RequestID {
  static let r1 = "00000000-0000-4000-8000-000000000001"
  static let r2 = "00000000-0000-4000-8000-000000000002"
  static let rA = "00000000-0000-4000-8000-00000000000a"
  static let rB = "00000000-0000-4000-8000-00000000000b"
}

/// The adjustments a transport told of, in order.
final class Adjustments: Sendable {
  private let state = Mutex<[RequestAdjustment]>([])

  var told: [RequestAdjustment] { state.withLock { $0 } }

  func record(_ adjustment: RequestAdjustment) { state.withLock { $0.append(adjustment) } }
}

/// Holds whatever waits at it until it is opened.
final class Gate: Sendable {
  private let state = Mutex((open: false, waiters: [CheckedContinuation<Void, Never>]()))

  func open() {
    let waiters = state.withLock { state in
      state.open = true
      defer { state.waiters = [] }
      return state.waiters
    }
    waiters.forEach { $0.resume() }
  }

  func wait() async {
    await withCheckedContinuation { waiter in
      let isOpen = state.withLock { state in
        if !state.open { state.waiters.append(waiter) }
        return state.open
      }
      if isOpen { waiter.resume() }
    }
  }
}

struct SessionFailed: Error {}

/// A model gateway in the test's process: each session it opens is a `ClientTransport` the generated client calls,
/// answered from a script for each operation, every call recorded. A listing or cancel with nothing scripted is
/// answered with the routes it was made with, or 204; any other call with nothing scripted is a 500.
final class FakeGateway: GatewaySessionOpener {
  private struct State {
    var answers: [String: [GatewayAnswer]] = [:]
    var calls: [GatewayCall] = []
    var opens = 0
    var failingOpens: Set<Int> = []
    var heldOpens: [Int: (gate: Gate?, clock: RecordingClock?, by: Duration)] = [:]
    var failed: Set<Int> = []
    var busy: Set<Int> = []
    var overlapped = false
    var canceled = false
    var cancelWaiters: [CheckedContinuation<Void, Never>] = []
  }

  private let routes: [Components.Schemas.ModelRoute]
  private let state = Mutex(State())

  init(routes: [Components.Schemas.ModelRoute] = [quickRoute]) { self.routes = routes }

  func script(_ operation: String, _ answers: GatewayAnswer...) {
    state.withLock { $0.answers[operation, default: []] += answers }
  }

  /// The opens, counted from 1, that fail.
  func failOpens(_ opens: Set<Int>) { state.withLock { $0.failingOpens = opens } }

  /// The open, counted from 1, that waits until `gate` is opened, then moves `clock` on by `duration`, as an open
  /// that took that long.
  func holdOpen(
    _ open: Int, until gate: Gate? = nil, advancing clock: RecordingClock? = nil,
    by duration: Duration = .zero
  ) {
    state.withLock { $0.heldOpens[open] = (gate, clock, duration) }
  }

  var calls: [GatewayCall] { state.withLock { $0.calls } }
  var opens: Int { state.withLock { $0.opens } }
  /// Whether a session was ever handed a call while it carried another.
  var overlapped: Bool { state.withLock { $0.overlapped } }

  func calls(_ operation: String) -> [GatewayCall] { calls.filter { $0.operation == operation } }

  func open() async throws -> any ClientTransport {
    let (number, fails, held) = state.withLock { state in
      state.opens += 1
      return (state.opens, state.failingOpens.contains(state.opens), state.heldOpens[state.opens])
    }
    if let held {
      await held.gate?.wait()
      held.clock?.advance(by: held.by)
    }
    if fails { throw SessionFailed() }
    return FakeSession(number: number, gateway: self)
  }

  fileprivate func answer(
    session: Int, _ request: HTTPRequest, _ body: HTTPBody?, operation: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    var bytes = Data()
    if let body { bytes = try await Data(collecting: body, upTo: 8 << 20) }
    let call = GatewayCall(
      session: session, operation: operation, path: request.path ?? "", headers: request.headerFields,
      body: bytes)
    let answer = try state.withLock { state throws(SessionFailed) in
      guard !state.failed.contains(session) else { throw SessionFailed() }
      state.overlapped = state.overlapped || !state.busy.insert(session).inserted
      state.calls.append(call)
      if operation == "cancelModelRequest" {
        state.canceled = true
        state.cancelWaiters.forEach { $0.resume() }
        state.cancelWaiters = []
      }
      return state.answers[operation]?.isEmpty == false ? state.answers[operation]?.removeFirst() : nil
    }
    defer { state.withLock { _ = $0.busy.remove(session) } }
    switch await resolved(answer ?? unscripted(operation)) {
    case .routes(let routes): return try json(200, Components.Schemas.ModelRoutes(routes: routes))
    case .started(let id): return try json(202, Components.Schemas.ModelRequestStarted(request_id: id))
    case .startedWithoutAnID: return try json(202, ["request_id": 7])
    case .stream(let stream): return try json(200, stream)
    case .canceled: return (HTTPResponse(status: .noContent), nil)
    case .problem(let status, let problem): return try json(status, problem)
    case .fail:
      state.withLock { _ = $0.failed.insert(session) }
      throw SessionFailed()
    case .gated, .advancing:
      preconditionFailure("taken apart above")
    case .holdUntilCanceled(let stream):
      await withCheckedContinuation { waiter in
        let resume = state.withLock { state in
          if state.canceled { return true }
          state.cancelWaiters.append(waiter)
          return false
        }
        if resume { waiter.resume() }
      }
      return try json(200, stream)
    }
  }

  /// The answer once its gate opened and its clock moved on.
  private func resolved(_ answer: GatewayAnswer) async -> GatewayAnswer {
    switch answer {
    case .gated(let gate, let next):
      await gate.wait()
      return await resolved(next)
    case .advancing(let clock, let duration, let next):
      clock.advance(by: duration)
      return await resolved(next)
    default:
      return answer
    }
  }

  private func unscripted(_ operation: String) -> GatewayAnswer {
    switch operation {
    case "listModelRoutes": .routes(routes)
    case "cancelModelRequest": .canceled
    default: .problem(500, .init(reason: "unscripted"))
    }
  }

  private func json(_ status: Int, _ value: some Encodable) throws -> (HTTPResponse, HTTPBody?) {
    var response = HTTPResponse(status: .init(code: status))
    response.headerFields[.contentType] = "application/json"
    return (response, HTTPBody(try JSONEncoder().encode(value)))
  }
}

private struct FakeSession: ClientTransport {
  let number: Int
  let gateway: FakeGateway

  func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    try await gateway.answer(session: number, request, body, operation: operationID)
  }
}

/// Makes start bodies of the right form around a placeholder object, signed by nothing, with a fresh salt each,
/// expiring the longest lifetime after they were made.
final class FakeSigner: ModelStartSigner {
  struct Signed: Equatable {
    let route: String
    let body: Data
    let maxCost: Int64
  }

  private let state = Mutex<[Signed]>([])
  private let object: Data
  var signed: [Signed] { state.withLock { $0 } }

  /// Its placeholder object is `objectSize` bytes, a few by default.
  init(objectSize: Int? = nil) {
    object = objectSize.map { Data(count: $0) } ?? Data("placeholder signed object".utf8)
  }

  func startBody(route: String, body: Data, maxCost: Int64) async throws -> ModelStartBody {
    state.withLock { $0.append(Signed(route: route, body: body, maxCost: maxCost)) }
    var generator = SystemRandomNumberGenerator()
    var writer = ByteWriter()
    writer.appendLong(object)
    writer.append(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    writer.append(body)
    return ModelStartBody(
      body: writer.bytes,
      expiresAt: Date().addingTimeInterval(TimeInterval(ModelRequestObject.maximumLifetime)))
  }
}

/// A clock whose sleeps end at once, after recording how long they were for.
final class RecordingClock: Clock {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private let state = Mutex((now: Instant(offset: .zero), slept: [Duration]()))

  var now: Instant { state.withLock { $0.now } }
  var minimumResolution: Duration { .zero }
  var slept: [Duration] { state.withLock { $0.slept } }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    try Task.checkCancellation()
    state.withLock { state in
      state.slept.append(state.now.duration(to: deadline))
      state.now = deadline
    }
  }

  func advance(by duration: Duration) { state.withLock { $0.now = $0.now.advanced(by: duration) } }
}

/// A clock whose sleeps say that they began, then last until their task is canceled.
final class HoldingClock: Clock {
  typealias Instant = RecordingClock.Instant

  private let begun = Mutex(0)

  var now: Instant { Instant(offset: .zero) }
  var minimumResolution: Duration { .zero }
  var sleeps: Int { begun.withLock { $0 } }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    begun.withLock { $0 += 1 }
    let (held, release) = AsyncStream<Never>.makeStream()
    await withTaskCancellationHandler {
      for await _ in held {}
    } onCancel: {
      release.finish()
    }
    throw CancellationError()
  }
}

let quickPrices = Components.Schemas.ModelPrices(
  input: 1_000_000, output: 5_000_000, cache_write: 1_250_000, cache_read: 100_000)

/// A route of the default `quick` model, bounded as the provider asks by default.
let quickRoute = Components.Schemas.ModelRoute(
  name: "quick", dialect: "anthropic-messages", model: "claude-haiku-5-5", max_tokens: 64_000,
  prices: quickPrices,
  versions: ["2026-10-21"], betas: [], efforts: ["low", "medium", "high"], fallbacks: false)

/// A read's answer of `text` from `offset`, with the provider's head, and an end when `end` is given.
func streamAnswer(
  _ text: some Collection<UInt8>, at offset: Int, status: Int64 = 200,
  end: Components.Schemas.ModelRequestEnd? = nil
) -> Components.Schemas.ModelStream {
  Components.Schemas.ModelStream(
    offset: Int64(offset), bytes: .init(text),
    upstream: .init(
      status: status, headers: .init(additionalProperties: ["Content-Type": "text/event-stream"])),
    end: end)
}

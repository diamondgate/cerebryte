import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteSession
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization

/// The client's carrier through any implementation of the API (docs/spec/session.md, "Over the API"): the generated
/// client over HTTP to a coordinator on this host, or the coordinator's own handlers. It carries the directory, the
/// responder hint, the handshake and each frame, and the enrollment operations, each sent once. An answer the API
/// defines is mapped as the client expects it; anything else throws, or is ``EnrollmentAnswer/unreachable``. Every
/// refusal's reason is checked first (``ProblemReason``).
public struct APICarrier<API: APIProtocol>: SessionCarrier, EnrollmentTransport {
  /// Above the largest accept: a signed object with two X-Wing values and one signature.
  static var acceptLimit: Int { 64 << 10 }

  private let api: API
  private let logger: Logger
  private let outage = Outage()

  public init(api: API, logger: Logger) {
    self.api = api
    self.logger = logger
  }

  public func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    switch try await EnrollmentCalls.answer(.directory(request), from: api) {
    case .rosters(let rosters): return .answer(rosters)
    case .refused(let problem): return .refused(problem)
    default: throw UndefinedAnswer()
    }
  }

  public func responder() async throws -> CarrierAnswer<ResponderHint> {
    switch try await api.getSessionResponder(.init()) {
    case .ok(let ok): return .answer(ResponderHint(id: try ok.body.json.responder))
    case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
    }
  }

  public func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    let body = Components.RequestBodies.SignedObject
      .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(hello))
    switch try await api.openSession(.init(body: body)) {
    case .ok(let ok):
      let accept = try ok.body.application_vnd_period_cerebryte_period_signed_hyphen_object
      return .answer(try await Data(collecting: accept, upTo: Self.acceptLimit))
    case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
    }
  }

  public func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    switch try await api.exchangeSessionFrame(
      .init(body: .application_vnd_period_cerebryte_period_session_hyphen_frame(HTTPBody(frame))))
    {
    case .ok(let ok):
      let answer = try ok.body.application_vnd_period_cerebryte_period_session_hyphen_frame
      return .answer(try await Data(collecting: answer, upTo: Frame.maximumCount))
    case .noContent: return .answer(nil)
    case .default(let status, let problem): return .refused(try CoordinatorProblem(status: status, problem))
    }
  }

  public func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    do {
      let answer = try await EnrollmentCalls.answer(call, from: api)
      outage.end()
      return answer
    } catch {
      // The error's type only: its description can carry what the coordinator sent. One warning per outage.
      logger.log(
        level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
        metadata: ["error": "\(type(of: error))"])
      return .unreachable
    }
  }
}

extension APICarrier where API == Client {
  /// Over plain HTTP to the coordinator at `address`, on this host.
  public init(address: CoordinatorAddress, logger: Logger) {
    self.init(address: address, configuration: .ephemeral, logger: logger)
  }

  /// For a session whose claims wait for work: as ``init(address:logger:)``, each request outlasting
  /// `claimWaitMaximumSeconds`, the longest claim wait the worker asks for.
  public init(address: CoordinatorAddress, claimWaitMaximumSeconds: Int64, logger: Logger) {
    self.init(
      address: address, configuration: .ephemeral,
      limits: Self.limits(claimWaitMaximumSeconds: claimWaitMaximumSeconds), logger: logger)
  }

  /// - Parameter configuration: the base configuration, hardened before use.
  init(
    address: CoordinatorAddress, configuration: URLSessionConfiguration,
    limits: URLSessionClientTransport.Limits = Self.limits, logger: Logger
  ) {
    self.init(
      api: Client(
        serverURL: address.url,
        transport: URLSessionClientTransport(configuration: configuration, limits: limits)),
      logger: logger)
  }

  /// A request is at most one frame; an answer at most the directory's, which carries rosters and prekeys outside a
  /// session. None waits on the coordinator for long.
  static var limits: URLSessionClientTransport.Limits {
    URLSessionClientTransport.Limits(
      requestBodyBytes: Frame.maximumCount, responseBodyBytes: 16 << 20, requestTimeout: 30,
      resourceTimeout: 60)
  }

  /// As ``limits``, but a request waits ``URLSessionClientTransport/requestTimeoutMargin`` beyond the longest claim
  /// wait, so a claim is never cut short, and the whole of one up to
  /// ``URLSessionClientTransport/resourceTimeout``.
  static func limits(claimWaitMaximumSeconds: Int64) -> URLSessionClientTransport.Limits {
    var limits = limits
    limits.requestTimeout =
      TimeInterval(claimWaitMaximumSeconds) + URLSessionClientTransport.requestTimeoutMargin
    limits.resourceTimeout = URLSessionClientTransport.resourceTimeout
    return limits
  }
}

/// An answer the API defines, but not one the operation can give: a directory call answered as another call.
struct UndefinedAnswer: Error {}

/// Whether the last enrollment call went unanswered.
private final class Outage: Sendable {
  private let unanswered = Mutex(false)

  /// Marks a call unanswered; true for the first since the coordinator last answered.
  func begin() -> Bool {
    unanswered.withLock { unanswered in
      defer { unanswered = true }
      return !unanswered
    }
  }

  func end() { unanswered.withLock { $0 = false } }
}

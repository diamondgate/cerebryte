import CerebryteJobs
import CerebryteQueue
import Foundation
import HTTPTypes
import Hummingbird
import OpenAPIHummingbird
import OpenAPIRuntime
import Synchronization

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer

/// What a coordinator taken over changes in what it answers the client. It serves sessions and runs every
/// operation as an honest one does, so each answer is sealed in the session and reaches the client intact: the
/// client has only its own checks against it.
enum Substitution: Sendable {
  /// A read of any job answers with job `served`'s record, as it stands.
  case reads(serving: String)
  /// A read of any job answers with job `served`'s record, relabeled as the job asked for.
  case relabeledReads(serving: String)
  /// The answer to a submission or a cancel names job `named`.
  case answers(naming: String)
  /// A read of a job answers with its record, with a key the schema does not define holding `value`, written into
  /// the JSON as raw bytes, escaped or not.
  case readsWithUnknownKey(value: String)
  /// A submission reaches the queue with its last byte changed, which breaks its signature.
  case corruptsSubmissions
  /// An answer about a job, to a read, a submission or a cancel, ends with `keys` added to its JSON, as raw text:
  /// repeated keys among them.
  case appendsKeys(String)
  /// The metrics text read answers with `bytes`.
  case metricsText(Data)
  /// A node's report is answered with `bytes`.
  case nodeMetricsReport(Data)
  /// A cancel is carried out, and its answer held back until the test releases it.
  case holdsCancelAnswers(HeldAnswer)
  /// A submission is carried out, and its answer held back until the test releases it.
  case holdsSubmitAnswers(HeldAnswer)
  /// The first cancels are answered 409 `roster_changed` and not carried out.
  case refusesCancelsAsRosterChanged(RosterChanges)
  /// A read of any job answers with its record, its `state_reason` replaced by `text`.
  case statesReason(String)
  /// Nothing is changed: for a test that only records what the client sends.
  case nothing
}

/// The requests a coordinator received, as it received them, and its answers, oldest first: a session's frames and
/// the requests they carry alike.
final class RecordedRequests: Sendable {
  struct Request: Sendable {
    let method: HTTPRequest.Method
    /// The operation's path template, such as `/jobs/{jobId}/cancel`.
    let path: String
    let body: Data
    /// The answer's body; empty while there is none, as for a request whose handler threw or has not returned.
    fileprivate(set) var response = Data()
  }

  private let recorded = Mutex<[Request]>([])

  var all: [Request] { recorded.withLock { $0 } }

  /// Records `request` as it is received; the number to give its answer.
  fileprivate func record(_ request: Request) -> Int {
    recorded.withLock { recorded in
      recorded.append(request)
      return recorded.count - 1
    }
  }

  fileprivate func answered(_ number: Int, with response: Data) {
    recorded.withLock { $0[number].response = response }
  }
}

/// Says when an answer is being held back, and holds it until released.
final class HeldAnswer: Sendable {
  private let arrival = AsyncStream<Void>.makeStream()
  private let releasing = AsyncStream<Void>.makeStream()

  func arrived() async { for await _ in arrival.stream { return } }
  func release() { releasing.continuation.finish() }

  fileprivate func hold() async {
    arrival.continuation.yield()
    for await _ in releasing.stream {}
  }
}

/// Counts the cancels received, the first `refusing` of which are refused.
final class RosterChanges: Sendable {
  private let refusing: Int
  private let count = Mutex(0)

  init(refusing: Int) { self.refusing = refusing }

  var received: Int { count.withLock { $0 } }

  fileprivate func refuses() -> Bool {
    count.withLock { count in
      count += 1
      return count <= refusing
    }
  }
}

extension CommandScene {
  /// The scene's coordinator, making `substitution`, and keeping each request and answer in `recording` if given.
  func dishonestApplication(
    _ substitution: Substitution, recording: RecordedRequests? = nil
  ) throws -> some ApplicationProtocol {
    let key = coordinatorKey
    let handlers = RecordedHandlers()
    let queue = queue
    let store = SessionStore(
      settings: SessionSettings(), clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { queue.heldRoster },
      replayStore: queue.replayStore, metrics: queue.metrics,
      alerts: AlertSink(metrics: queue.metrics, clock: coordinatorClock, logger: log.logger),
      logger: log.logger, frameFreshness: JobObjects.heartbeatFreshness)
    let sessions = SessionService(
      store: store,
      responder: ResponderIdentity(
        queue: queue, loadKey: { _ in key }, clock: clockGuard.clock, logger: log.logger,
        failureLogWindow: SessionSettings().refusalAlertWindowSeconds),
      handlers: handlers, logger: log.logger)
    let router = Router()
    // A listener of its own, as the coordinator's direct listener is.
    router.add(middleware: DirectListenerMiddleware())
    let alerts = AlertSink(metrics: queue.metrics, clock: coordinatorClock, logger: log.logger)
    let clock = CoordinatorClock(
      clockGuard: clockGuard, alerts: alerts, metrics: queue.metrics, logger: log.logger)
    let limits = SignedRequestLimits(
      settings: RateLimitSettings(), elapsed: { [clockGuard] in clockGuard.elapsed }, metrics: queue.metrics,
      alerts: alerts,
      logger: log.logger)
    try CoordinatorAPI(queue: queue, clock: clock, sessions: sessions, limits: limits, logger: log.logger)
      .registerHandlers(
        on: SubstitutingTransport(
          transport: RecordingTransport(transport: router, recorded: handlers), substitution: substitution,
          recording: recording),
        middlewares: [ErrorHandlingMiddleware()])
    // The API holds the session service weakly; the application holds it, as the coordinator's does.
    return Application(
      router: router, configuration: .init(address: .hostname("localhost", port: 0)),
      services: [SessionShutdown(sessions: sessions)], logger: log.logger)
  }
}

/// Runs `body` with the address of the scene's coordinator making `substitution`, keeping each request and answer
/// in `recording` if given.
func serving(
  _ scene: CommandScene, making substitution: Substitution, recording: RecordedRequests? = nil,
  _ body: @Sendable (String) async throws -> Void
) async throws {
  try await serving(try scene.dishonestApplication(substitution, recording: recording), body)
}

/// Registers each handler with `transport`, changed as `substitution` says, and recorded as received.
private struct SubstitutingTransport: ServerTransport {
  typealias Handler = RecordedHandlers.Handler

  let transport: any ServerTransport
  let substitution: Substitution
  let recording: RecordedRequests?

  func register(_ handler: @escaping Handler, method: HTTPRequest.Method, path: String) throws {
    var registered = substituted(handler, method: method, path: path)
    if let recording { registered = recorded(registered, in: recording, method: method, path: path) }
    try transport.register(registered, method: method, path: path)
  }

  private func recorded(
    _ handler: @escaping Handler, in recording: RecordedRequests, method: HTTPRequest.Method, path: String
  ) -> Handler {
    { request, body, metadata in
      let bytes = try await collected(body)
      let number = recording.record(.init(method: method, path: path, body: bytes ?? Data()))
      let (response, answer) = try await handler(request, bytes.map { HTTPBody($0) }, metadata)
      let answered = try await collected(answer)
      recording.answered(number, with: answered ?? Data())
      return (response, answered.map { HTTPBody($0) })
    }
  }

  private func substituted(_ handler: @escaping Handler, method: HTTPRequest.Method, path: String) -> Handler
  {
    switch (substitution, method, path) {
    case (.reads(let served), .get, "/jobs/{jobId}"):
      return { request, body, _ in
        try await handler(request, body, ServerRequestMetadata(pathParameters: ["jobId": Substring(served)]))
      }
    case (.relabeledReads(let served), .get, "/jobs/{jobId}"):
      return { request, body, metadata in
        let asked = String(metadata.pathParameters["jobId"] ?? "")
        let (response, answer) = try await handler(
          request, body, ServerRequestMetadata(pathParameters: ["jobId": Substring(served)]))
        return (response, try await relabeled(answer, as: asked))
      }
    case (.answers(let named), .post, "/jobs"), (.answers(let named), .post, "/jobs/{jobId}/cancel"):
      return { request, body, metadata in
        let (response, answer) = try await handler(request, body, metadata)
        return (response, try await relabeled(answer, as: named))
      }
    case (.holdsCancelAnswers(let held), .post, "/jobs/{jobId}/cancel"),
      (.holdsSubmitAnswers(let held), .post, "/jobs"):
      return { request, body, metadata in
        let answer = try await handler(request, body, metadata)
        await held.hold()
        return answer
      }
    case (.refusesCancelsAsRosterChanged(let changes), .post, "/jobs/{jobId}/cancel"):
      return { request, body, metadata in
        guard changes.refuses() else { return try await handler(request, body, metadata) }
        return (
          HTTPResponse(status: .conflict, headerFields: [.contentType: "application/json"]),
          HTTPBody(#"{"reason":"roster_changed"}"#)
        )
      }
    case (.corruptsSubmissions, .post, "/jobs"):
      return { request, body, metadata in
        guard let body else { return try await handler(request, nil, metadata) }
        var bytes = try await Data(collecting: body, upTo: 1 << 24)
        if let last = bytes.indices.last { bytes[last] ^= 0x01 }
        return try await handler(request, HTTPBody(bytes), metadata)
      }
    case (.appendsKeys(let keys), .get, "/jobs/{jobId}"), (.appendsKeys(let keys), .post, "/jobs"),
      (.appendsKeys(let keys), .post, "/jobs/{jobId}/cancel"):
      return { request, body, metadata in
        let (response, answer) = try await handler(request, body, metadata)
        guard let answer else { return (response, nil) }
        var bytes = try await Data(collecting: answer, upTo: 1 << 24)
        guard let end = bytes.lastIndex(of: UInt8(ascii: "}")) else { return (response, HTTPBody(bytes)) }
        bytes.insert(contentsOf: Data(keys.utf8), at: end)
        return (response, HTTPBody(bytes))
      }
    case (.readsWithUnknownKey(let value), .get, "/jobs/{jobId}"):
      return { request, body, metadata in
        let (response, answer) = try await handler(request, body, metadata)
        guard let answer else { return (response, nil) }
        var bytes = try await Data(collecting: answer, upTo: 1 << 24)
        bytes.insert(
          contentsOf: Data(#""x_note":"\#(value)","#.utf8), at: bytes.index(after: bytes.startIndex))
        return (response, HTTPBody(bytes))
      }
    case (.metricsText(let bytes), .get, "/metrics/text"),
      (.nodeMetricsReport(let bytes), .get, "/nodes/{nodeId}/metrics-report"):
      return { request, body, metadata in
        let (response, _) = try await handler(request, body, metadata)
        return (response, HTTPBody(bytes))
      }
    case (.statesReason(let text), .get, "/jobs/{jobId}"):
      return { request, body, metadata in
        let (response, answer) = try await handler(request, body, metadata)
        guard let bytes = try await collected(answer) else { return (response, nil) }
        guard var job = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
          job["state_reason"] != nil
        else { return (response, HTTPBody(bytes)) }
        job["state_reason"] = text
        return (response, HTTPBody(try JSONSerialization.data(withJSONObject: job)))
      }
    default:
      return handler
    }
  }
}

/// The bytes of `body`, which can be read only once.
private func collected(_ body: HTTPBody?) async throws -> Data? {
  guard let body else { return nil }
  return try await Data(collecting: body, upTo: 1 << 24)
}

/// `answer`, a job's JSON, naming job `jobID` instead.
private func relabeled(_ answer: HTTPBody?, as jobID: String) async throws -> HTTPBody? {
  guard let answer else { return nil }
  let bytes = try await Data(collecting: answer, upTo: 1 << 24)
  guard var job = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], job["job_id"] != nil else {
    return HTTPBody(bytes)
  }
  job["job_id"] = jobID
  return HTTPBody(try JSONSerialization.data(withJSONObject: job))
}

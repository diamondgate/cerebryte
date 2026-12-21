import CerebryteQueue
import Foundation
import HTTPTypes
import Hummingbird
import OpenAPIHummingbird
import OpenAPIRuntime

@testable import CerebryteCoordinator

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
}

extension CommandScene {
  /// The scene's coordinator, making `substitution`.
  func dishonestApplication(_ substitution: Substitution) throws -> some ApplicationProtocol {
    let key = coordinatorKey
    let handlers = RecordedHandlers()
    let queue = queue
    let store = SessionStore(
      settings: SessionSettings(), clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { queue.heldRoster },
      replayStore: queue.replayStore, metrics: queue.metrics,
      alerts: AlertSink(metrics: queue.metrics, clock: coordinatorClock, logger: log.logger),
      logger: log.logger)
    let sessions = SessionService(
      store: store,
      responder: ResponderIdentity(queue: queue, loadKey: { _ in key }, clock: clockGuard.clock),
      handlers: handlers, logger: log.logger)
    let router = Router()
    let clock = CoordinatorClock(
      clockGuard: clockGuard,
      alerts: AlertSink(metrics: queue.metrics, clock: coordinatorClock, logger: log.logger),
      metrics: queue.metrics, logger: log.logger)
    try CoordinatorAPI(queue: queue, clock: clock, sessions: sessions, logger: log.logger)
      .registerHandlers(
        on: SubstitutingTransport(
          transport: RecordingTransport(transport: router, recorded: handlers), substitution: substitution),
        middlewares: [ErrorHandlingMiddleware()])
    // The API holds the session service weakly; the application holds it, as the coordinator's does.
    return Application(
      router: router, configuration: .init(address: .hostname("localhost", port: 0)),
      services: [SessionShutdown(sessions: sessions)], logger: log.logger)
  }
}

/// Runs `body` with the address of the scene's coordinator making `substitution`.
func serving(
  _ scene: CommandScene, making substitution: Substitution, _ body: @Sendable (String) async throws -> Void
) async throws {
  try await serving(try scene.dishonestApplication(substitution), body)
}

/// Registers each handler with `transport`, changed as `substitution` says.
private struct SubstitutingTransport: ServerTransport {
  typealias Handler = RecordedHandlers.Handler

  let transport: any ServerTransport
  let substitution: Substitution

  func register(_ handler: @escaping Handler, method: HTTPRequest.Method, path: String) throws {
    try transport.register(substituted(handler, method: method, path: path), method: method, path: path)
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
    default:
      return handler
    }
  }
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

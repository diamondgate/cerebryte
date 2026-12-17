import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization

@testable import CerebryteWorker

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(level: Logger.Level, message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(level: Logger.Level, message: String, metadata: Logger.Metadata)] { entries.withLock { $0 } }

  /// The messages logged, in order.
  var messages: [String] { all.map(\.message) }

  /// The entries with this message.
  func entries(_ message: String) -> [(level: Logger.Level, message: String, metadata: Logger.Metadata)] {
    all.filter { $0.message == message }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// The alerts a worker raised, in order.
final class CapturedAlerts: Sendable {
  private let alerts = Mutex<[WorkerAlert]>([])

  var all: [WorkerAlert] { alerts.withLock { $0 } }

  var sink: @Sendable (WorkerAlert) -> Void { { alert in self.alerts.withLock { $0.append(alert) } } }
}

extension Fleet {
  /// The worker identity of `node`, with the key this fleet's roster lists for it.
  func nodeIdentity(_ node: String = Fleet.mac) -> NodeIdentity {
    NodeIdentity(nodeID: node, signingKey: key(node))
  }
}

/// A coordinator a test answers by hand: each request waits until the test answers it. A request whose sender is
/// cancelled is answered as unreachable.
final class ScriptedTransport: CoordinatorTransport {
  private struct Pending {
    let id: UUID
    let request: CoordinatorRequest
    let continuation: CheckedContinuation<CoordinatorAnswer, Never>
  }

  private let pending = Mutex<[Pending]>([])
  private let sentCount = Mutex(0)

  /// Every request sent so far.
  var sent: Int { sentCount.withLock { $0 } }

  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    let id = UUID()
    sentCount.withLock { $0 += 1 }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        pending.withLock { $0.append(Pending(id: id, request: request, continuation: continuation)) }
      }
    } onCancel: {
      let cancelled = pending.withLock { pending -> Pending? in
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        return pending.remove(at: index)
      }
      cancelled?.continuation.resume(returning: .unreachable)
    }
  }

  /// The oldest request not yet answered, once one is sent.
  func next() async throws -> ScriptedRequest {
    try await eventually { pending.withLock { !$0.isEmpty } }
    let first = pending.withLock { $0.removeFirst() }
    return ScriptedRequest(request: first.request, continuation: first.continuation)
  }

  /// Whether a request is waiting for an answer.
  var hasPending: Bool { pending.withLock { !$0.isEmpty } }
}

/// One request sent to a ``ScriptedTransport``; answer it exactly once.
struct ScriptedRequest {
  let request: CoordinatorRequest
  let continuation: CheckedContinuation<CoordinatorAnswer, Never>

  func answer(_ answer: CoordinatorAnswer) { continuation.resume(returning: answer) }

  var object: SignedObject {
    get throws { try SignedObject(parsing: request.object) }
  }

  func body<T: Decodable>(_ type: T.Type) throws -> T {
    try JSONDecoder().decode(T.self, from: try object.body)
  }
}

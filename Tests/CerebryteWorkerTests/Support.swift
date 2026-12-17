import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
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

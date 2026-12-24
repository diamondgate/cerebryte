import CerebryteQueue
import Logging
import Synchronization

let warnMilliseconds = ClockOffsetLimitSettings.defaults.warnMilliseconds
let refuseMilliseconds = ClockOffsetLimitSettings.defaults.refuseMilliseconds

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(level: Logger.Level, message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(level: Logger.Level, message: String, metadata: Logger.Metadata)] { entries.withLock { $0 } }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// Text written, as a command writes to standard error.
final class Written: Sendable {
  private let text = Mutex("")
  var all: String { text.withLock { $0 } }
  func write(_ more: String) { text.withLock { $0 += more } }
}

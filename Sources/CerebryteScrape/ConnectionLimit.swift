import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import Hummingbird
import HummingbirdCore
import Logging
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// A listener's limit on the connections it holds open (docs/operations.md, "Connection limits"). At the limit the
/// listener stops accepting: further connections wait in the kernel's listen backlog until one it holds closes, and
/// once the backlog is full the kernel turns new ones away. Each pause is counted in `listener_accept_paused_total`,
/// and logged as
/// `listener_connection_limit` at most once per window. The control API's listener and the scrape listener each
/// have one.
public struct ConnectionLimit: AvailableConnectionsDelegate {
  /// Connections the server accepts in one read of its listening socket before it asks the limit again: NIO's
  /// default `maxMessagesPerRead`, 4, which Hummingbird leaves as it is.
  public static let acceptedPerRead = 4
  /// How far past its limit a burst of connections can take a listener.
  public static let burstOvershoot = acceptedPerRead - 1
  /// Seconds between two `listener_connection_limit` lines of one listener; the pauses between are counted.
  public static let logWindowSeconds: Int64 = 60

  private let connections: Connections

  /// - Parameters:
  ///   - clock: wall time for the log's window.
  public init(
    listener: ListenerLabel, maximum: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    connections = Connections(
      listener: listener, maximum: maximum, metrics: metrics, clock: clock, logger: logger)
  }

  public func connectionOpened() { connections.change(by: 1) }

  public func connectionClosed() { connections.change(by: -1) }

  public func isAcceptingNewConnections() -> Bool { connections.accepting() }
}

/// One listener's open connections, as the server opens and closes them, and whether it has stopped accepting.
private final class Connections: Sendable {
  private struct State {
    var open = 0
    var paused = false
    var window = EventWindow(seconds: ConnectionLimit.logWindowSeconds)
  }

  /// What the limit answers the server.
  private enum Answer: Equatable {
    case accepting
    case stillPaused
    /// The first refusal since the listener last accepted: a pause begins, logged when `suppressed` is not nil.
    case paused(suppressed: Int?)
  }

  let listener: ListenerLabel
  let maximum: Int64
  let metrics: MetricRegistry
  let clock: any WallClock
  let logger: Logger
  private let state = Mutex(State())

  init(
    listener: ListenerLabel, maximum: Int64, metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) {
    self.listener = listener
    self.maximum = maximum
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
    metrics.set(MetricCatalogue.listenerConnections, to: 0, labels: [LabelValue(listener)])
  }

  func change(by count: Int) {
    state.withLock { state in
      state.open += count
      metrics.set(MetricCatalogue.listenerConnections, to: Double(state.open), labels: [LabelValue(listener)])
    }
  }

  func accepting() -> Bool {
    let now = wholeSeconds(clock.now())
    let answer = state.withLock { state -> Answer in
      guard Int64(state.open) >= maximum else {
        state.paused = false
        return .accepting
      }
      guard !state.paused else { return .stillPaused }
      state.paused = true
      return .paused(suppressed: state.window.admit(listener.rawValue, at: now))
    }
    guard case .paused(let suppressed) = answer else { return answer == .accepting }
    metrics.increment(MetricCatalogue.listenerAcceptPausedTotal, labels: [LabelValue(listener)])
    if let suppressed {
      logger.warning(
        "listener_connection_limit",
        metadata: [
          "listener": "\(listener.rawValue)", "connections_max": "\(maximum)", "suppressed": "\(suppressed)",
        ])
    }
    return false
  }
}

/// The open descriptors a process's listeners may take with their sockets and connections, beside those it has open
/// at its start, the server's event loops among them, and those it holds back for what it opens after: its database
/// and the files it reads (docs/operations.md, "Connection limits"). A process whose limits
/// could take more than it may open refuses to start.
public enum DescriptorBudget {
  /// A listener's connection limit, and the setting that sets it.
  public struct Listener: Equatable, Sendable {
    public let setting: String
    public let maximum: Int64

    public init(setting: String, maximum: Int64) {
      self.setting = setting
      self.maximum = maximum
    }
  }

  /// The descriptors a process has open, and the most it may.
  public struct Usage: Equatable, Sendable {
    public let open: Int64
    public let limit: Int64

    public init(open: Int64, limit: Int64) {
      self.open = open
      self.limit = limit
    }
  }

  /// Limits and a reserve that could need more descriptors, beside those already open, than the process may open.
  public struct Exceeded: Error, Equatable, CustomStringConvertible {
    public let listeners: [Listener]
    public let reserved: Int64
    /// The setting of the reserve; none for a fixed one.
    public let reserveSetting: String?
    public let usage: Usage

    public var needed: Int64 { DescriptorBudget.needed(listeners, reserved: reserved, open: usage.open) }

    public var description: String {
      let limits = listeners.map { "\($0.setting) \($0.maximum)" }.joined(separator: ", ")
      let reserve = reserveSetting.map { "\($0) \(reserved)" } ?? "\(reserved) held back"
      return """
        the \(usage.open) descriptors already open, the server's event loops among them, the listeners' connection \
        limits (\(limits)), each with its listening socket and up to \(ConnectionLimit.burstOvershoot) more \
        connections in a burst, and the descriptors reserved (\(reserve)) need \(needed) open descriptors; this \
        process may open \(usage.limit) (RLIMIT_NOFILE). Lower them, or raise the process's limit: under launchd, \
        with SoftResourceLimits NumberOfFiles in its property list
        """
    }
  }

  /// The descriptors this process has open could not be counted.
  public struct Uncounted: Error, Equatable, CustomStringConvertible {
    public let path: String
    public let code: Int32

    public var description: String {
      "the descriptors this process has open could not be counted from \(path): \(String(cString: strerror(code)))"
    }
  }

  static func needed(_ listeners: [Listener], reserved: Int64, open: Int64) -> Int64 {
    listeners.reduce(open + reserved) { $0 + held(by: $1) }
  }

  /// The most descriptors `listener` holds: its listening socket, and its connections up to its limit and a burst.
  static func held(by listener: Listener) -> Int64 {
    1 + listener.maximum + Int64(ConnectionLimit.burstOvershoot)
  }

  /// Refuses `listeners`' sockets and limits, each limit with its burst, and the `reserved` descriptors, when
  /// together with the descriptors `usage` has open they could need more than its limit.
  public static func check(
    _ listeners: [Listener], reserved: Int64, reserveSetting: String?, in usage: Usage
  ) throws(Exceeded) {
    guard needed(listeners, reserved: reserved, open: usage.open) <= usage.limit else {
      throw Exceeded(listeners: listeners, reserved: reserved, reserveSetting: reserveSetting, usage: usage)
    }
  }

  /// This process's descriptors, counted once the servers' event loops exist: each loop holds descriptors of its
  /// own, one on macOS and three on Linux, made with the loop, and the listeners run on them.
  public static func current() throws(Uncounted) -> Usage {
    _ = EventLoopGroupProvider.singleton.eventLoopGroup
    return Usage(open: try openDescriptors(), limit: processLimit())
  }

  /// The descriptors this process has open: the entries of its descriptor directory, but the one the listing opens.
  static func openDescriptors() throws(Uncounted) -> Int64 {
    #if canImport(Darwin)
      let path = "/dev/fd"
    #else
      let path = "/proc/self/fd"
    #endif
    guard let directory = opendir(path) else { throw Uncounted(path: path, code: errno) }
    defer { closedir(directory) }
    let listing = dirfd(directory)
    var open: Int64 = 0
    errno = 0
    while let entry = readdir(directory) {
      let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
      }
      // `.` and `..` are not numbers.
      guard let descriptor = Int32(name), descriptor != listing else { continue }
      open += 1
    }
    guard errno == 0 else { throw Uncounted(path: path, code: errno) }
    return open
  }

  /// The most descriptors this process may have open: its soft RLIMIT_NOFILE, and on macOS no more than the
  /// kernel's per-process ceiling, `kern.maxfilesperproc`, which holds whatever the limit says. 0 when either cannot
  /// be read, so nothing starts on a limit that is not known.
  public static func processLimit() -> Int64 {
    var limits = rlimit()
    #if canImport(Glibc)
      let read = getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limits)
    #else
      let read = getrlimit(RLIMIT_NOFILE, &limits)
    #endif
    guard read == 0 else { return 0 }
    #if canImport(Darwin)
      var ceiling: Int32 = 0
      var size = MemoryLayout<Int32>.size
      guard sysctlbyname("kern.maxfilesperproc", &ceiling, &size, nil, 0) == 0 else { return 0 }
      return limit(soft: UInt64(limits.rlim_cur), ceiling: Int64(ceiling))
    #else
      return limit(soft: UInt64(limits.rlim_cur), ceiling: nil)
    #endif
  }

  /// A soft limit of `soft` descriptors, under the kernel's `ceiling` if it has one. RLIM_INFINITY is `Int64.max` on
  /// macOS and `UInt64.max` on Linux: either, as any value from `Int64.max` up, is no limit of the process's own.
  static func limit(soft: UInt64, ceiling: Int64?) -> Int64 {
    let own = soft >= UInt64(Int64.max) ? Int64.max : Int64(soft)
    return min(own, ceiling ?? .max)
  }
}

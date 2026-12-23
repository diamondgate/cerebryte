import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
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
/// none is refused. Each pause is counted in `listener_accept_paused_total`, and logged as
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

/// The open descriptors a process's listeners may take with their connections, beside the ones it holds back for
/// everything else: its database, its logs and the server's own (docs/operations.md, "Connection limits"). A process
/// whose limits could take more than it may open refuses to start.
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

  /// Limits and a reserve that could need more descriptors than the process may open.
  public struct Exceeded: Error, Equatable, CustomStringConvertible {
    public let listeners: [Listener]
    public let reserved: Int64
    /// The setting of the reserve; none for a fixed one.
    public let reserveSetting: String?
    /// The descriptors the process may open.
    public let limit: Int64

    public var needed: Int64 { DescriptorBudget.needed(listeners, reserved: reserved) }

    public var description: String {
      let limits = listeners.map { "\($0.setting) \($0.maximum)" }.joined(separator: ", ")
      let reserve = reserveSetting.map { "\($0) \(reserved)" } ?? "\(reserved) held back"
      return """
        the listeners' connection limits (\(limits)), with up to \(ConnectionLimit.burstOvershoot) more \
        connections each in a burst, and the descriptors reserved (\(reserve)) need \(needed) open descriptors; \
        this process may open \(limit) (RLIMIT_NOFILE). Lower them, or raise the process's limit: under launchd, \
        with SoftResourceLimits NumberOfFiles in its property list
        """
    }
  }

  static func needed(_ listeners: [Listener], reserved: Int64) -> Int64 {
    listeners.reduce(reserved) { $0 + $1.maximum + Int64(ConnectionLimit.burstOvershoot) }
  }

  /// Refuses `listeners`' limits, each with its burst, and the `reserved` descriptors, when together they could
  /// need more than `limit`.
  public static func check(
    _ listeners: [Listener], reserved: Int64, reserveSetting: String?, limit: Int64
  ) throws(Exceeded) {
    guard needed(listeners, reserved: reserved) <= limit else {
      throw Exceeded(listeners: listeners, reserved: reserved, reserveSetting: reserveSetting, limit: limit)
    }
  }

  /// The most descriptors this process may have open: its soft RLIMIT_NOFILE. 0 when it cannot be read, so nothing
  /// starts on a limit that is not known.
  public static func processLimit() -> Int64 {
    var limits = rlimit()
    #if canImport(Glibc)
      let read = getrlimit(__rlimit_resource_t(RLIMIT_NOFILE.rawValue), &limits)
    #else
      let read = getrlimit(RLIMIT_NOFILE, &limits)
    #endif
    guard read == 0 else { return 0 }
    // RLIM_INFINITY is past any Int64.
    let soft = UInt64(limits.rlim_cur)
    return soft >= UInt64(Int64.max) ? .max : Int64(soft)
  }
}

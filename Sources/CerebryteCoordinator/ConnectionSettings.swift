import CerebryteScrape

/// The control API listener's connection limits, overall and for each peer, its bounds on a connection's idle time and on how long its answers
/// may stall, its deadline for reading a request, and the descriptors the coordinator holds back beside its listeners (docs/operations.md, "Connection limits"), each a `serve` setting with
/// a range.
public struct ConnectionSettings: Equatable, Sendable {
  /// A setting's name, as `serve` and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<ConnectionSettings, Int64> & Sendable
  }

  /// Connections the control API's listener holds open at most; past it, new ones wait until one closes.
  public var maximum: Int64 = 128
  /// Connections the control API's listener holds open at most from one peer address other than a loopback one; past
  /// it, the peer's new ones are closed unserved (``PeerConnectionLimit``). Loopback peers share one address, so the
  /// listener's own limit bounds them.
  public var perPeerMaximum: Int64 = 16
  /// Descriptors held back beside those open at the start and every listener's socket, connections and burst: for
  /// what the coordinator opens after its start, its database and the files it reads.
  public var descriptorsReserved: Int64 = 64
  /// Seconds the control API's listener gives a request, headers and body, to arrive whole from its first byte; past
  /// them it answers 408 and closes the connection (``RequestReadDeadline``).
  public var requestReadSeconds: Int64 = 10
  /// Seconds the control API's listener keeps a connection on which it reads no part of a request and writes no
  /// answer: from when it opens, and between requests. A request waiting for its answer, such as a claim's long poll,
  /// is not idle. Well above the workers' 15 s heartbeat interval, so a worker's connection is not closed just as
  /// the worker sends its next heartbeat on it.
  public var idleSeconds: Int64 = 30
  /// Seconds the control API's listener lets bytes of a connection's answers wait with none of them sent; past them
  /// it closes the connection. It sees progress only when the client's TCP stack takes bytes, in steps the client's
  /// buffering sets, up to about 1 MB as measured on macOS, where the listener runs, so a reader of a large answer
  /// should keep above roughly 1 MB per bound.
  public var writeStallSeconds: Int64 = 30

  public init() {}

  public static let settings: [Setting] = [connectionsLimit, perPeer, reserve, requestRead, idle, writeStall]

  static let connectionsLimit = Setting(name: "connections_max", range: 16...4_096, keyPath: \.maximum)
  static let perPeer = Setting(name: "connections_per_peer_max", range: 2...4_096, keyPath: \.perPeerMaximum)
  static let reserve = Setting(
    name: "descriptors_reserved", range: 32...1_024, keyPath: \.descriptorsReserved)
  static let requestRead = Setting(name: "request_read_seconds", range: 1...60, keyPath: \.requestReadSeconds)
  static let idle = Setting(name: "connection_idle_seconds", range: 1...60, keyPath: \.idleSeconds)
  static let writeStall = Setting(name: "write_stall_seconds", range: 1...60, keyPath: \.writeStallSeconds)

  /// A setting outside its range.
  public struct OutOfRange: Error, Equatable, CustomStringConvertible {
    public let name: String
    public let value: Int64
    public let range: ClosedRange<Int64>

    public var description: String {
      "\(name) is \(value); it must be from \(range.lowerBound) to \(range.upperBound)"
    }
  }

  /// Refuses the first setting outside its range.
  public func validate() throws(OutOfRange) {
    for setting in Self.settings where !setting.range.contains(self[keyPath: setting.keyPath]) {
      throw OutOfRange(name: setting.name, value: self[keyPath: setting.keyPath], range: setting.range)
    }
  }

  /// Each setting with its value and default, in the order of ``settings``.
  var values: [(name: String, value: Int64, standard: Int64)] {
    let standard = ConnectionSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }

  /// Refuses the control API listener's socket and limit, the scrape listener's when there is one, each limit with
  /// its burst, and the reserve, when together with the descriptors `usage` has open they could need more than its limit. `serve`
  /// checks before it makes or opens anything in its state directory, so a refused start changes nothing there.
  public func checkDescriptors(
    scrape: ScrapeSettings?, in usage: DescriptorBudget.Usage
  ) throws(DescriptorBudget.Exceeded) {
    let api = DescriptorBudget.Listener(setting: Self.connectionsLimit.name, maximum: maximum)
    try DescriptorBudget.check(
      [api] + [scrape?.connectionLimit].compactMap { $0 }, reserved: descriptorsReserved,
      reserveSetting: Self.reserve.name, in: usage)
  }
}

import CerebryteMetrics
import CerebryteProtocol
import Logging

/// The scrape listener's settings (docs/operations.md, "Scraping the metrics"), each a setting of the process that
/// serves it, with a range.
public struct ScrapeSettings: Equatable, Sendable {
  /// A setting's name, as the command line and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<ScrapeSettings, Int64> & Sendable
  }

  /// Seconds one rendering of the metrics answers every scrape for; scrapes within it render nothing.
  public var cacheSeconds: Int64 = 1
  /// Seconds between two `metrics_scrape_refused` lines for one reason; the refusals between are counted.
  public var refusalLogWindowSeconds: Int64 = 60
  /// Connections the listener holds open at most; past it, new ones wait until one closes (docs/operations.md,
  /// "Connection limits").
  public var connectionsMaximum: Int64 = 8
  /// The allowance of the listener's rate on answers, in seconds, as the control API listener's is
  /// (docs/operations.md, "Connection limits").
  public var writeStallSeconds: Int64 = 30
  /// Bytes a second the listener holds the bytes of a connection's waiting answers to past the allowance.
  public var writeMinBytesPerSecond: Int64 = 16 << 10
  /// Seconds the listener lets bytes of a connection's answers wait to be sent without a break.
  public var writeWaitMaxSeconds: Int64 = 300

  public init() {}

  public static let settings: [Setting] = [
    Setting(name: "metrics_scrape_cache_seconds", range: 1...60, keyPath: \.cacheSeconds),
    Setting(
      name: "metrics_scrape_refusal_log_window_seconds", range: 1...3_600, keyPath: \.refusalLogWindowSeconds),
    connectionsLimit, writeStall, writeMinRate, writeWaitMax,
  ]

  public static let connectionsLimit = Setting(
    name: "metrics_scrape_connections_max", range: 2...64, keyPath: \.connectionsMaximum)
  static let writeStall = Setting(
    name: "metrics_scrape_write_stall_seconds", range: 1...60, keyPath: \.writeStallSeconds)
  static let writeMinRate = Setting(
    name: "metrics_scrape_write_min_bytes_per_second", range: (2 << 10)...(1 << 20),
    keyPath: \.writeMinBytesPerSecond)
  static let writeWaitMax = Setting(
    name: "metrics_scrape_write_wait_max_seconds", range: 30...3_600, keyPath: \.writeWaitMaxSeconds)

  /// The listener's connection limit, for its process's descriptor check.
  public var connectionLimit: DescriptorBudget.Listener {
    DescriptorBudget.Listener(setting: Self.connectionsLimit.name, maximum: connectionsMaximum)
  }

  /// The listener's bounds on delivering its answers, as these settings give them, counted and logged as
  /// `listener`'s.
  func writeStalls(
    listener: ListenerLabel, metrics: MetricRegistry, clock: any WallClock, logger: Logger
  ) -> WriteStalls {
    WriteStalls(
      listener: listener, allowanceSeconds: writeStallSeconds, minimumBytesPerSecond: writeMinBytesPerSecond,
      maximumWaitSeconds: writeWaitMaxSeconds, metrics: metrics, clock: clock, logger: logger)
  }

  /// Refuses a cap on how long the listener's answers may wait that the largest answer, read at
  /// `metrics_scrape_write_min_bytes_per_second` as configured, outlasts after `metrics_scrape_write_stall_seconds`
  /// (``WaitCapTooShort``). Its process checks before it makes or opens anything in its state directory.
  public func checkWaitCap() throws(WaitCapTooShort) {
    try WaitCapTooShort.check(
      cap: .init(setting: Self.writeWaitMax.name, value: writeWaitMaxSeconds),
      rate: .init(setting: Self.writeMinRate.name, value: writeMinBytesPerSecond),
      allowance: .init(setting: Self.writeStall.name, value: writeStallSeconds))
  }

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
  public var values: [(name: String, value: Int64, standard: Int64)] {
    let standard = ScrapeSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }
}

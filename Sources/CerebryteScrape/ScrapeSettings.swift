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
  /// Seconds the listener lets bytes of a connection's answers wait with none of them sent; past them it closes the
  /// connection (docs/operations.md, "Connection limits").
  public var writeStallSeconds: Int64 = 30

  public init() {}

  public static let settings: [Setting] = [
    Setting(name: "metrics_scrape_cache_seconds", range: 1...60, keyPath: \.cacheSeconds),
    Setting(
      name: "metrics_scrape_refusal_log_window_seconds", range: 1...3_600, keyPath: \.refusalLogWindowSeconds),
    connectionsLimit,
    Setting(name: "metrics_scrape_write_stall_seconds", range: 1...60, keyPath: \.writeStallSeconds),
  ]

  public static let connectionsLimit = Setting(
    name: "metrics_scrape_connections_max", range: 2...64, keyPath: \.connectionsMaximum)

  /// The listener's connection limit, for its process's descriptor check.
  public var connectionLimit: DescriptorBudget.Listener {
    DescriptorBudget.Listener(setting: Self.connectionsLimit.name, maximum: connectionsMaximum)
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

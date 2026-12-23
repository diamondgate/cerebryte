/// Each identity's budgets (docs/operations.md, "Rate limits"), each a `serve` setting with a range: one for its
/// requests, inside a session or a directory read outside one, and one for its hellos, so hellos sent to force new
/// handshakes cannot starve the requests of a session already open.
public struct RateLimitSettings: Equatable, Sendable {
  /// A setting's name, as `serve` and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<RateLimitSettings, Int64> & Sendable
  }

  /// Requests one identity has answered a minute at most. A worker's steady load is under about 30.
  public var requestsPerMinute: Int64 = 600
  /// Hellos one identity has taken a minute at most. A worker opens two sessions as it starts.
  public var handshakesPerMinute: Int64 = 12

  public init() {}

  public static let settings: [Setting] = [
    Setting(name: "rate_limit_requests_per_minute", range: 60...6_000, keyPath: \.requestsPerMinute),
    Setting(name: "rate_limit_handshakes_per_minute", range: 2...120, keyPath: \.handshakesPerMinute),
  ]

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
    let standard = RateLimitSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }
}

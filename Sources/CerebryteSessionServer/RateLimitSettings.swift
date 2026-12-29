import Foundation

/// Each identity's budgets (docs/operations.md, "Rate limits"), each a `serve` setting with a range: one for its
/// requests, inside a session or a directory read outside one, and one for its hellos, so hellos sent to force new
/// handshakes cannot starve the requests of a session already open. Beside them, the cap on checks of signatures
/// nothing has authenticated yet, which no budget bounds, since no identity is known until one passes.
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
  /// Checks of signatures nothing has authenticated yet run at once at most: a hello's, an enrollment operation's the
  /// authority signs, and outside a session a directory read's or a roster's, roster checkpoint's or clock reset's.
  /// Past it, each is refused `verification_busy`. Twice the active cores by default, within the range.
  public var verificationsMaximum: Int64 = RateLimitSettings.verificationsRange.clamp(
    2 * Int64(ProcessInfo.processInfo.activeProcessorCount))

  public init() {}

  static let verificationsRange: ClosedRange<Int64> = 1...256

  public static let settings: [Setting] = [
    Setting(name: "rate_limit_requests_per_minute", range: 60...6_000, keyPath: \.requestsPerMinute),
    Setting(name: "rate_limit_handshakes_per_minute", range: 2...120, keyPath: \.handshakesPerMinute),
    Setting(name: "verifications_max", range: verificationsRange, keyPath: \.verificationsMaximum),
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
  package var values: [(name: String, value: Int64, standard: Int64)] {
    let standard = RateLimitSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }
}

extension ClosedRange<Int64> {
  /// `value`, or the bound of the range it is beyond.
  fileprivate func clamp(_ value: Int64) -> Int64 { Swift.min(Swift.max(value, lowerBound), upperBound) }
}

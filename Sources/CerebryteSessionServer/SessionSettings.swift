/// The coordinator's session limits (docs/operations.md, "Coordinator settings"), each a `serve` setting with a
/// range. The idle and total-age limits are the decided ceilings: their ranges end at their defaults, so a setting
/// can only tighten them.
public struct SessionSettings: Equatable, Sendable {
  /// A setting's name, as `serve` and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<SessionSettings, Int64> & Sendable
  }

  /// Seconds a pending session waits for its finish.
  public var pendingSeconds: Int64 = 30
  /// Seconds a session stays open with no frame either way.
  public var idleSeconds: Int64 = 3_600
  /// Seconds a session stays open at most.
  public var maximumAgeSeconds: Int64 = 43_200
  /// Open and pending sessions one identity holds at most; at the limit its longest-idle one with no request in
  /// flight is ended, or its longest-idle one when each has a request in flight. At least 2, so
  /// a worker may hold a session for its claim beside one for its other requests.
  public var perIdentity: Int64 = 6
  /// Open and pending sessions held at most.
  public var total: Int64 = 256
  /// Pending sessions held at most.
  public var pending: Int64 = 64
  /// `session_handshake_refusals` is raised once more than this many handshakes are refused within the window.
  public var refusalAlertThreshold: Int64 = 20
  public var refusalAlertWindowSeconds: Int64 = 60

  public init() {}

  public static let settings: [Setting] = [
    Setting(name: "session_pending_seconds", range: 5...120, keyPath: \.pendingSeconds),
    Setting(name: "session_idle_seconds", range: 60...3_600, keyPath: \.idleSeconds),
    Setting(name: "session_max_age_seconds", range: 300...43_200, keyPath: \.maximumAgeSeconds),
    Setting(name: "sessions_per_identity", range: 2...16, keyPath: \.perIdentity),
    totalLimit,
    pendingLimit,
    Setting(name: "session_refusal_alert_threshold", range: 5...1_000, keyPath: \.refusalAlertThreshold),
    Setting(
      name: "session_refusal_alert_window_seconds", range: 10...3_600, keyPath: \.refusalAlertWindowSeconds),
  ]

  static let totalLimit = Setting(name: "sessions_total", range: 16...4_096, keyPath: \.total)
  static let pendingLimit = Setting(name: "sessions_pending", range: 8...512, keyPath: \.pending)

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
    let standard = SessionSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }
}

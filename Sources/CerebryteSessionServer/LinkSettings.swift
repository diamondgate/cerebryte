import CerebryteProtocol

/// The coordinator's limits on the gateway links and the routed sessions they carry (docs/spec/link.md, "Limits";
/// docs/spec/session.md, "Routed sessions"), each a `serve` setting with a range.
public struct LinkSettings: Equatable, Sendable {
  /// A setting's name, as `serve` and the log write it, and its range.
  public struct Setting: Sendable {
    public let name: String
    public let range: ClosedRange<Int64>
    public let keyPath: WritableKeyPath<LinkSettings, Int64> & Sendable
  }

  /// Exchanges in flight on one link at most: a hello waiting for its accept, or a frame for its answer.
  public var exchangesInFlight: Int64 = Link.defaultExchangesInFlight
  /// Bytes queued on one link and not yet written, at most; past it, new frames are refused at the coordinator.
  public var queuedBytes: Int64 = 32 << 20
  /// Frames the coordinator forwards for one routed session a second at most; past it, each is refused.
  public var routedFramesPerSecond: Int64 = 16
  /// Bytes of one routed session's frames on their way to its responder at once at most: one frame by default.
  /// A `close` is not held to it, so a device can always end its session.
  public var routedSessionBytesInFlight: Int64 = Int64(LinkMessage.maximumCount)
  /// `routed_frames_refused` is raised once more than this many frames of one routed session are refused within the
  /// window.
  public var routedFramesRefusedAlertThreshold: Int64 = 100
  public var routedFramesRefusedAlertWindowSeconds: Int64 = 300
  /// Seconds a hello or a frame sent on a link waits for its answer, after which it is answered
  /// `responder_unavailable`.
  public var exchangeSeconds: Int64 = 60
  /// Seconds a new link has to send its sign-in, after which it is closed.
  public var signInSeconds: Int64 = 10

  public init() {}

  public static let settings: [Setting] = [
    Setting(
      name: "link_exchanges_in_flight", range: Link.exchangesInFlightRange, keyPath: \.exchangesInFlight),
    Setting(name: "link_queued_bytes", range: (8 << 20)...(512 << 20), keyPath: \.queuedBytes),
    Setting(name: "routed_frames_per_second", range: 4...256, keyPath: \.routedFramesPerSecond),
    Setting(
      name: "routed_session_bytes_in_flight",
      range: Int64(LinkMessage.maximumCount)...Int64(4 * LinkMessage.maximumCount),
      keyPath: \.routedSessionBytesInFlight),
    Setting(
      name: "routed_frames_refused_alert_threshold", range: 10...10_000,
      keyPath: \.routedFramesRefusedAlertThreshold),
    Setting(
      name: "routed_frames_refused_alert_window_seconds", range: 60...3_600,
      keyPath: \.routedFramesRefusedAlertWindowSeconds),
    Setting(name: "link_exchange_seconds", range: 30...300, keyPath: \.exchangeSeconds),
    Setting(name: "link_sign_in_seconds", range: 1...60, keyPath: \.signInSeconds),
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
    let standard = LinkSettings()
    return Self.settings.map { ($0.name, self[keyPath: $0.keyPath], standard[keyPath: $0.keyPath]) }
  }
}

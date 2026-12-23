import CerebryteCore
import CerebryteQueue

/// When the session alerts are raised (docs/operations.md, "Alerts"). What anyone who can reach the API can cause as
/// often as they like is raised at most once per window.
struct SessionAlarms: Sendable {
  private let threshold: Int
  private let window: Int64
  /// The times of the latest refusals, one more than the threshold at most: enough to tell whether more than the
  /// threshold fell within the window.
  private var refusals: [Int64] = []
  private var refusalsRaisedAt: Int64?
  private var capacityRaised = false
  private var suiteFloor: EventWindow
  private var frameRejections: EventWindow
  private var refusalLog: EventWindow
  private var helloRefusalLog: EventWindow

  /// The (signer, reason) pairs whose hello refusals are windowed at once. Only a key a roster names makes a pair, so
  /// the rosters bound them; the cap bounds the memory they take whatever those list.
  static let helloRefusalKeys = 1_024

  init(_ settings: SessionSettings) {
    threshold = Int(settings.refusalAlertThreshold)
    window = settings.refusalAlertWindowSeconds
    suiteFloor = EventWindow(seconds: settings.refusalAlertWindowSeconds)
    frameRejections = EventWindow(seconds: settings.refusalAlertWindowSeconds)
    refusalLog = EventWindow(seconds: settings.refusalAlertWindowSeconds)
    helloRefusalLog = EventWindow(
      seconds: settings.refusalAlertWindowSeconds, capacity: Self.helloRefusalKeys)
  }

  /// Whether a handshake refused at `now` raises `session_handshake_refusals`: more than the threshold within the
  /// window, and none raised within it. Refusals and a raise after `now`, by a clock a reset took back, count for
  /// nothing.
  mutating func refusal(at now: Int64) -> Bool {
    refusals.removeAll { $0 > now }
    refusals.append(now)
    if refusals.count > threshold + 1 { refusals.removeFirst(refusals.count - threshold - 1) }
    guard refusals.count > threshold, let oldest = refusals.first, now - oldest < window,
      refusalsRaisedAt.map({ !(0..<window).contains(now - $0) }) ?? true
    else { return false }
    refusalsRaisedAt = now
    return true
  }

  /// Whether a hello refused for capacity raises `session_capacity_reached`: not again until a hello is held.
  mutating func capacityReached() -> Bool {
    defer { capacityRaised = true }
    return !capacityRaised
  }

  mutating func held() { capacityRaised = false }

  /// The number of `session_refused` lines for `reason` suppressed since the last one logged, when this one at `now`
  /// is logged. For refusals before any signature verified; the reasons are a fixed set.
  mutating func refusalLogged(_ reason: String, at now: Int64) -> Int? { refusalLog.admit(reason, at: now) }

  /// The number of `session_refused` lines for a hello `peer` signed, refused for `reason` after its signatures
  /// verified, suppressed since the last one logged, when this one at `now` is logged. A reason holds no space, so
  /// each (reason, signer) pair has a key of its own, and a hello signed by no roster key one per reason.
  mutating func helloRefusalLogged(_ reason: String, peer: String?, at now: Int64) -> Int? {
    helloRefusalLog.admit(peer.map { "\(reason) \($0)" } ?? reason, at: now)
  }

  /// The number of `session_suite_below_floor` suppressed since the last one raised, when this one at `now` is raised.
  mutating func suiteBelowFloor(at now: Int64) -> Int? { suiteFloor.admit("suite_below_floor", at: now) }

  /// The number of `session_frame_rejected` suppressed since the last one raised, when this one at `now` is raised.
  mutating func frameRejected(at now: Int64) -> Int? { frameRejections.admit("frame_rejected", at: now) }
}

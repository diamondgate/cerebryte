import CerebryteQueue

/// The session counters, under the names reserved for the metrics endpoint (docs/operations.md, "Sessions"), held
/// until it exports them.
struct SessionCounters: Equatable, Sendable {
  /// `handshakes_total{result}`: hellos `refused`, and handshakes whose finish `opened` their session or was refused.
  var handshakes: [String: Int] = [:]
  /// `handshake_seconds`: how many handshakes were timed, from hello to finish, and their total time.
  var handshakesTimed = 0
  var handshakeTime = Duration.zero
  /// `envelope_rejects_total{reason}`: hellos, finishes and frames that failed their checks, by reason.
  var envelopeRejects: [String: Int] = [:]
  /// `replay_rejects_total`: hellos refused as already seen.
  var replayRejects = 0
}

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
  private var refusalLog: EventWindow

  init(_ settings: SessionSettings) {
    threshold = Int(settings.refusalAlertThreshold)
    window = settings.refusalAlertWindowSeconds
    suiteFloor = EventWindow(seconds: settings.refusalAlertWindowSeconds)
    refusalLog = EventWindow(seconds: settings.refusalAlertWindowSeconds)
  }

  /// Whether a handshake refused at `now` raises `session_handshake_refusals`: more than the threshold within the
  /// window, and none raised within it.
  mutating func refusal(at now: Int64) -> Bool {
    refusals.append(now)
    if refusals.count > threshold + 1 { refusals.removeFirst(refusals.count - threshold - 1) }
    guard refusals.count > threshold, let oldest = refusals.first, now - oldest < window,
      refusalsRaisedAt.map({ now - $0 >= window }) ?? true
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

  /// The number of `session_suite_below_floor` suppressed since the last one raised, when this one at `now` is raised.
  mutating func suiteBelowFloor(at now: Int64) -> Int? { suiteFloor.admit("suite_below_floor", at: now) }
}

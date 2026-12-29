import CerebryteCore

/// What a node logs and raises for the clock events its guard wrote (docs/operations.md, "Time sync"), the same on
/// the coordinator and on a worker. Fed each batch ``ClockGuard/checkpoint()`` and ``ClockGuard/flush()`` return,
/// in order, so the log follows the event log.
public struct ClockReport: Sendable {
  /// One log line: its stable token, whether it is a warning rather than info, and its metadata.
  public struct Line: Equatable, Sendable {
    public let token: String
    public let isWarning: Bool
    public let metadata: [String: String]
  }

  /// An alert the events raise.
  public enum Alert: Equatable, Sendable {
    /// The node went `behind`: once per episode, which lasts until it is `ok` again.
    case clockBehind(behindSeconds: Int64, highWater: Int64)
    /// The system clock stepped forward, or creeping steps added up to a step, and the new time waits to settle.
    case clockSteppedForward(stepSeconds: Int64, settleSeconds: Int64)
  }

  /// Seconds on the monotonic clock between two lines of one state change a reading that ran out of tries made.
  public static let exhaustedChangeWindowSeconds: Int64 = 60

  private let settleSeconds: Int64
  private let readSpreadMilliseconds: Int64
  private var behindRaised = false
  /// The state changes readings that ran out of tries made, by `from>to`, logged once a window.
  private var exhaustedChanges = EventWindow(seconds: exhaustedChangeWindowSeconds)

  public init(settings: ClockGuardSettings) {
    settleSeconds = settings.stepSettleSeconds
    readSpreadMilliseconds = settings.readSpreadMilliseconds
  }

  /// One line for the readings of `reads` that ran out of tries, if any did: how many, and the widest spread of the
  /// samples they used. The node logs it as it writes its mark, so a starved process logs once a write, not once a
  /// reading.
  public func report(_ reads: ClockReads) -> Line? {
    guard reads.exhausted > 0, let widest = reads.widestExhaustedSpread else { return nil }
    return Line(
      token: "clock_read_exhausted", isWarning: true,
      metadata: [
        "readings": "\(reads.exhausted)", "max_spread_milliseconds": "\(roundedUpMilliseconds(widest))",
        "limit_milliseconds": "\(readSpreadMilliseconds)", "tries": "\(ClockGuard.readTries)",
      ])
  }

  /// How many of `event`'s change were left out since one was last logged, when it is logged at `elapsed`; nil when
  /// it is left out.
  private mutating func admitExhaustedChange(_ event: ClockEvent, at elapsed: Duration) -> Int? {
    let change = "\(event.from?.rawValue ?? "none")>\(event.to?.rawValue ?? "none")"
    return exhaustedChanges.admit(change, at: elapsed.components.seconds)
  }

  /// The lines and alerts of `events`, oldest first, at `elapsed` on the node's monotonic clock.
  public mutating func report(_ events: [ClockEvent], at elapsed: Duration) -> (
    lines: [Line], alerts: [Alert]
  ) {
    var lines: [Line] = []
    var alerts: [Alert] = []
    for event in events {
      switch event.kind {
      case .started:
        lines.append(
          Line(
            token: "clock_gap_at_start", isWarning: false,
            metadata: [
              "gap_seconds": event.seconds.map(String.init) ?? "none", "state": event.to?.rawValue ?? "none",
              "high_water": "\(event.highWater)",
            ]))
        // The start's `seconds` is the system clock less the mark: how far behind, negated.
        let behind = event.seconds.map { $0 == .min ? .max : max(0, -$0) } ?? 0
        if event.to == .behind, let alert = enteredBehind(event, behind: behind) {
          alerts.append(alert)
        }
      case .stateChanged, .resetApplied, .quarantineCompleted:
        var metadata = [
          "from": event.from?.rawValue ?? "none", "to": event.to?.rawValue ?? "none",
          "behind_seconds": "\(event.seconds ?? 0)", "high_water": "\(event.highWater)",
        ]
        // A starved process can flap at every reading: each such change is logged once a window, with how many
        // were left out since. The event and any alert are not.
        let logged = event.byExhaustedReading ? admitExhaustedChange(event, at: elapsed) : 0
        if let logged {
          if event.byExhaustedReading { metadata["suppressed"] = "\(logged)" }
          lines.append(Line(token: "clock_state_changed", isWarning: event.to != .ok, metadata: metadata))
        }
        if event.to == .behind, let alert = enteredBehind(event, behind: event.seconds ?? 0) {
          alerts.append(alert)
        }
        if event.to == .ok { behindRaised = false }
      case .steppedForward, .driftDetected:
        let step = event.seconds ?? 0
        lines.append(
          Line(
            token: "clock_stepped_forward", isWarning: true,
            metadata: [
              "step_seconds": "\(step)", "settle_seconds": "\(settleSeconds)",
              "cause": event.kind == .driftDetected ? "drift" : "step",
            ]))
        alerts.append(.clockSteppedForward(stepSeconds: step, settleSeconds: settleSeconds))
      case .stepVetoed:
        lines.append(
          Line(
            token: "clock_step_vetoed", isWarning: true,
            metadata: ["step_seconds": "\(event.seconds ?? 0)", "high_water": "\(event.highWater)"]))
      case .stepAdopted:
        lines.append(
          Line(
            token: "clock_step_adopted", isWarning: false,
            metadata: ["step_seconds": "\(event.seconds ?? 0)", "high_water": "\(event.highWater)"]))
      case .startUnconfirmed, .restored:
        // The start's own line says it began unconfirmed; a restore writes its event with the node stopped.
        break
      }
    }
    return (lines, alerts)
  }

  private mutating func enteredBehind(_ event: ClockEvent, behind: Int64) -> Alert? {
    guard !behindRaised else { return nil }
    behindRaised = true
    return .clockBehind(behindSeconds: behind, highWater: event.highWater)
  }
}

/// Whole milliseconds of `spread`, rounded up, so a spread just past the limit never reads as within it.
private func roundedUpMilliseconds(_ spread: Duration) -> Int64 {
  let whole = milliseconds(spread)
  return whole < .max && .milliseconds(whole) < spread ? whole + 1 : whole
}

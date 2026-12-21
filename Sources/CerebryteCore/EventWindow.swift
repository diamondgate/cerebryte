/// Lets one event of each kind through per window and counts the rest: for what an unauthenticated caller can make
/// a process report as often as it likes, so a flood costs a count, not a log line or an alert each.
package struct EventWindow: Sendable {
  /// Seconds between two events of one kind let through.
  let seconds: Int64
  private var kinds: [String: (lastLetThrough: Int64, suppressed: Int)] = [:]

  package init(seconds: Int64) { self.seconds = seconds }

  /// The number of `kind` suppressed since the last let through, when this one is let through at `now`; nil when it
  /// is suppressed. The kinds are a fixed set of names, so what is kept is bounded. A window that began after `now`,
  /// by a clock a reset took back, is over.
  package mutating func admit(_ kind: String, at now: Int64) -> Int? {
    guard let held = kinds[kind], (0..<seconds).contains(now - held.lastLetThrough) else {
      let suppressed = kinds[kind]?.suppressed ?? 0
      kinds[kind] = (now, 0)
      return suppressed
    }
    kinds[kind] = (held.lastLetThrough, held.suppressed + 1)
    return nil
  }
}

/// Lets one event of each kind through per window and counts the rest: for what an unauthenticated caller can make
/// a process report as often as it likes, so a flood costs a count, not a log line or an alert each.
package struct EventWindow: Sendable {
  /// Seconds between two events of one kind let through.
  let seconds: Int64
  /// The kinds kept at most; nil for kinds that are a fixed set of names, so what is kept is bounded by itself.
  let capacity: Int?
  private var kinds: [String: (lastLetThrough: Int64, suppressed: Int)] = [:]

  package init(seconds: Int64, capacity: Int? = nil) {
    self.seconds = seconds
    self.capacity = capacity
  }

  /// The number of `kind` suppressed since the last let through, when this one is let through at `now`; nil when it
  /// is suppressed. A window that began after `now`, by a clock a reset took back, is over. A new kind at the
  /// capacity ends the kind let through longest ago, which loses only its count of those suppressed.
  package mutating func admit(_ kind: String, at now: Int64) -> Int? {
    guard let held = kinds[kind], (0..<seconds).contains(now - held.lastLetThrough) else {
      let suppressed = kinds[kind]?.suppressed ?? 0
      if kinds[kind] == nil { makeRoom() }
      kinds[kind] = (now, 0)
      return suppressed
    }
    kinds[kind] = (held.lastLetThrough, held.suppressed + 1)
    return nil
  }

  /// Ends the kind let through longest ago once the capacity is reached; the kind settles a tie, so the choice never
  /// depends on dictionary order.
  private mutating func makeRoom() {
    guard let capacity, kinds.count >= capacity,
      let oldest = kinds.min(by: { ($0.value.lastLetThrough, $0.key) < ($1.value.lastLetThrough, $1.key) })
    else { return }
    kinds[oldest.key] = nil
  }
}

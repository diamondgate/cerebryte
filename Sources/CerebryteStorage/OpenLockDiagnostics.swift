// TEMPORARY DIAGNOSTIC (branch diag/open-lock-timing). This file and its call site in OpenDatabases exist only to
// read CI logs for cerebryte#59 and will never be merged. It records how long each state-database open waits for
// and holds the process-wide `OpenDatabases.opening` lock, and prints a summary to standard error as the process
// exits. When tests ran is read from the CI log's own timestamps.

import Dispatch
import Foundation
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

enum OpenLockDiagnostics {
  private struct Open {
    let wait: UInt64
    let hold: UInt64
    let temporary: Bool
    let thread: String
    let file: String
    let requestedAt: UInt64
    let releasedAt: UInt64
  }

  private struct State {
    var opens: [Open] = []
    var waiting = 0
    var maxWaiting = 0
    var registered = false
  }

  private static let state = Mutex(State())

  static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

  static func lockRequested() {
    let first = state.withLock { state -> Bool in
      defer { state.registered = true }
      state.waiting += 1
      state.maxWaiting = max(state.maxWaiting, state.waiting)
      return !state.registered
    }
    if first { atexit { OpenLockDiagnostics.report() } }
  }

  static func lockAcquired() { state.withLock { $0.waiting -= 1 } }

  static func recordOpen(path: String, requested: UInt64, acquired: UInt64, released: UInt64) {
    let open = Open(
      wait: acquired - requested, hold: released - acquired, temporary: path.contains("cerebryte-test-"),
      thread: "\(pthread_self())", file: (path as NSString).lastPathComponent, requestedAt: requested,
      releasedAt: released)
    state.withLock { $0.opens.append(open) }
  }

  private static func millis(_ nanos: UInt64) -> String { String(format: "%.1f", Double(nanos) / 1e6) }

  private static func summary(_ values: [UInt64]) -> String {
    guard !values.isEmpty else { return "none" }
    let sorted = values.sorted()
    func pick(_ fraction: Double) -> String {
      millis(sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))])
    }
    return "total=\(millis(sorted.reduce(0, +)))ms p50=\(pick(0.5))ms p90=\(pick(0.9))ms "
      + "p99=\(pick(0.99))ms max=\(pick(1))ms"
  }

  private static func report() {
    let snapshot = state.withLock { $0 }
    var lines = ["DIAG opens=\(snapshot.opens.count) maxConcurrentWaiters=\(snapshot.maxWaiting)"]
    for (label, temporary) in [("temp", true), ("other", false)] {
      let subset = snapshot.opens.filter { $0.temporary == temporary }
      lines.append("DIAG \(label) count=\(subset.count)")
      lines.append("DIAG \(label) wait \(summary(subset.map(\.wait)))")
      lines.append("DIAG \(label) hold \(summary(subset.map(\.hold)))")
    }
    lines.append("DIAG threads that opened: \(Set(snapshot.opens.map(\.thread)).count)")
    lines.append("DIAG opens that waited over 1s: \(snapshot.opens.filter { $0.wait > 1_000_000_000 }.count)")
    if let largest = snapshot.opens.max(by: { $0.wait < $1.wait }) {
      lines.append(
        "DIAG largest wait \(millis(largest.wait))ms for \(largest.file) hold=\(millis(largest.hold))ms")
    }
    for open in snapshot.opens.sorted(by: { $0.hold > $1.hold }).prefix(5) {
      lines.append("DIAG long hold \(millis(open.hold))ms \(open.file) temp=\(open.temporary)")
    }
    if let origin = snapshot.opens.map(\.requestedAt).min() {
      let releases = snapshot.opens.map(\.releasedAt).sorted()
      var previous = origin
      var longest: (from: UInt64, to: UInt64) = (origin, origin)
      for release in releases {
        if release - previous > longest.to - longest.from { longest = (previous, release) }
        previous = release
      }
      func seconds(_ nanos: UInt64) -> String { String(format: "%.2f", Double(nanos - origin) / 1e9) }
      lines.append("DIAG first open requested at process uptime \(origin / 1_000_000_000)s (opens are +0)")
      lines.append(
        "DIAG last open released at +\(seconds(releases[releases.count - 1]))s; longest gap between opens "
          + "+\(seconds(longest.from))s to +\(seconds(longest.to))s")
    }
    FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
  }
}

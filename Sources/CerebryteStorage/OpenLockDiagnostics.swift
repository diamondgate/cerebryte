// TEMPORARY DIAGNOSTIC (branch diag/open-lock-timing). This file and its call sites exist only to read CI logs
// for cerebryte#59 and will never be merged. It records how long each state-database open waits for and holds the
// process-wide `OpenDatabases.opening` lock, when each test bundle's tests begin and end, and prints a summary to
// standard error as the process exits.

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

public enum OpenLockDiagnostics {
  private struct Open {
    let waitNanos: UInt64
    let holdNanos: UInt64
    let temporary: Bool
    let thread: String
    let file: String
    let atNanos: UInt64
  }

  private struct State {
    var opens: [Open] = []
    var waiting = 0
    var maxWaiting = 0
    var firstStart: [String: UInt64] = [:]
    var ends: [(bundle: String, atNanos: UInt64)] = []
    var starts: [UInt64] = []
    var registered = false
  }

  private static let state = Mutex(State())

  static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

  private static func registerExitReport() {
    let first = state.withLock { state -> Bool in
      defer { state.registered = true }
      return !state.registered
    }
    if first { atexit { OpenLockDiagnostics.report() } }
  }

  static func lockRequested() {
    registerExitReport()
    state.withLock {
      $0.waiting += 1
      $0.maxWaiting = max($0.maxWaiting, $0.waiting)
    }
  }

  static func lockAcquired() { state.withLock { $0.waiting -= 1 } }

  static func recordOpen(path: String, requested: UInt64, acquired: UInt64, released: UInt64) {
    let open = Open(
      waitNanos: acquired - requested, holdNanos: released - acquired, temporary: path.contains("cerebryte-test-"),
      thread: "\(pthread_self())", file: (path as NSString).lastPathComponent, atNanos: released)
    state.withLock { $0.opens.append(open) }
  }

  /// Called by the test harness as a test (or a case of one) begins.
  public static func testBegan(bundle: String) {
    registerExitReport()
    let at = now()
    state.withLock {
      $0.starts.append(at)
      if $0.firstStart[bundle] == nil { $0.firstStart[bundle] = at }
    }
  }

  public static func testEnded(bundle: String) {
    let at = now()
    state.withLock { $0.ends.append((bundle, at)) }
  }

  private static func percentiles(_ values: [UInt64]) -> String {
    guard !values.isEmpty else { return "none" }
    let sorted = values.sorted()
    func pick(_ fraction: Double) -> String {
      String(format: "%.1f", Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * fraction))]) / 1e6)
    }
    let total = Double(sorted.reduce(0, +)) / 1e6
    return "total=\(String(format: "%.0f", total))ms p50=\(pick(0.5))ms p90=\(pick(0.9))ms p99=\(pick(0.99))ms max=\(pick(1))ms"
  }

  private static func report() {
    let snapshot = state.withLock { $0 }
    var lines: [String] = ["DIAG open-lock: opens=\(snapshot.opens.count) maxConcurrentWaiters=\(snapshot.maxWaiting)"]
    for (label, temporary) in [("temp", true), ("other", false)] {
      let subset = snapshot.opens.filter { $0.temporary == temporary }
      lines.append("DIAG \(label) count=\(subset.count)")
      lines.append("DIAG \(label) wait \(percentiles(subset.map(\.waitNanos)))")
      lines.append("DIAG \(label) hold \(percentiles(subset.map(\.holdNanos)))")
    }
    lines.append("DIAG threads that opened: \(Set(snapshot.opens.map(\.thread)).count)")
    if let largest = snapshot.opens.max(by: { $0.waitNanos < $1.waitNanos }) {
      lines.append(
        "DIAG largest wait \(largest.waitNanos / 1_000_000)ms for \(largest.file) on \(largest.thread) hold=\(largest.holdNanos / 1_000_000)ms"
      )
    }
    for open in snapshot.opens.sorted(by: { $0.holdNanos > $1.holdNanos }).prefix(5) {
      lines.append("DIAG long hold \(open.holdNanos / 1_000_000)ms \(open.file) temp=\(open.temporary)")
    }
    if let origin = snapshot.starts.min() {
      func seconds(_ nanos: UInt64) -> String { String(format: "%.2f", Double(Int64(nanos) - Int64(origin)) / 1e9) }
      for (bundle, at) in snapshot.firstStart.sorted(by: { $0.value < $1.value }) {
        lines.append("DIAG bundle \(bundle) first test began at +\(seconds(at))s")
      }
      let ends = snapshot.ends.map(\.atNanos).sorted()
      var previous = origin
      var longest: (from: UInt64, to: UInt64) = (origin, origin)
      for end in ends {
        if end - previous > longest.to - longest.from { longest = (previous, end) }
        previous = end
      }
      lines.append(
        "DIAG tests ended=\(ends.count) longest window with no test finishing: +\(seconds(longest.from))s to +\(seconds(longest.to))s (\((longest.to - longest.from) / 1_000_000)ms)"
      )
      let waits = snapshot.opens.filter { $0.waitNanos > 1_000_000_000 }.count
      lines.append("DIAG opens that waited over 1s for the lock: \(waits)")
    }
    fputs(lines.joined(separator: "\n") + "\n", stderr)
  }
}

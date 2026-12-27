import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Time since the machine booted, asleep included, and the boot it belongs to.
struct BootReading: Equatable, Sendable {
  let bootID: String
  let elapsed: Duration
}

/// Where the guard reads boot time, written with the mark so the next start in the same boot can tell time that
/// passed from a step of the system clock. Only tests supply another.
protocol BootClock: Sendable {
  /// Nil when the machine does not say.
  func now() -> BootReading?
}

/// The machine's boot clock: the clock `ContinuousClock` reads, which `ContinuousClock` itself does not expose as
/// time since boot, with the boot's id. On Darwin, `CLOCK_MONOTONIC_RAW` and `kern.bootsessionuuid`; on Linux,
/// `CLOCK_BOOTTIME` and `/proc/sys/kernel/random/boot_id`.
///
/// The boot's id is read once per process, the first time a clock is made: a boot's id does not change while a
/// process runs in it, and every sample of the clocks reads the boot clock. One the machine did not give then leaves
/// the clock saying nothing for the life of the process.
struct SystemBootClock: BootClock {
  private static let processBootID = bootID()
  private let bootID: String?

  init() { bootID = Self.processBootID }

  /// A clock whose boot id `readingBootID` reads, once, as it is made.
  init(readingBootID: () -> String?) { bootID = readingBootID() }

  func now() -> BootReading? {
    guard let bootID, let elapsed = Self.elapsed() else { return nil }
    return BootReading(bootID: bootID, elapsed: elapsed)
  }

  private static func elapsed() -> Duration? {
    var spec = timespec()
    #if canImport(Darwin)
      let clock = CLOCK_MONOTONIC_RAW
    #else
      let clock = CLOCK_BOOTTIME
    #endif
    guard clock_gettime(clock, &spec) == 0 else { return nil }
    return .seconds(Int64(spec.tv_sec)) + .nanoseconds(Int64(spec.tv_nsec))
  }

  private static func bootID() -> String? {
    #if canImport(Darwin)
      var size = 0
      guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
      var bytes = [CChar](repeating: 0, count: size)
      guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
      let id = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    #else
      guard let contents = try? String(contentsOfFile: "/proc/sys/kernel/random/boot_id", encoding: .utf8)
      else { return nil }
      let id = contents.trimmingCharacters(in: .whitespacesAndNewlines)
    #endif
    return id.isEmpty ? nil : id
  }
}

/// One boot, its time since boot read from `elapsed`: for a guard whose clocks follow the system clock.
struct FollowingBootClock: BootClock {
  let elapsed: @Sendable () -> Duration

  func now() -> BootReading? { BootReading(bootID: "following", elapsed: elapsed()) }
}

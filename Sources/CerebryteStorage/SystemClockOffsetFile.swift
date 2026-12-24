// Compiled into debug builds alone, so a release build has no way to step a node's clock.
#if DEBUG
  import CerebryteProtocol
  import Foundation
  import Synchronization

  /// **Development only.** A node's system clock read at an offset its operator changes while it runs, by writing a
  /// file, for stepping a running process's clock without changing the machine's (docs/operations.md, "Clock faults
  /// in development").
  extension NodeClocks {
    /// How far the file's offset may move the system clock either way, in milliseconds: the same 10 years as
    /// ``systemClockOffsetRange``.
    public static let systemClockOffsetFileRange: ClosedRange<Int64> =
      (systemClockOffsetRange.lowerBound * 1_000)...(systemClockOffsetRange.upperBound * 1_000)

    /// How long a reading of the file is used before the file is read again, by the monotonic clock.
    public static let systemClockOffsetFileRereadInterval = Duration.seconds(1)

    /// The machine's clocks, with the system clock read at the offset the file at `path` holds: a whole number of
    /// milliseconds, ahead, or behind when negative, within ``systemClockOffsetFileRange``. The file is read again
    /// at most once every ``systemClockOffsetFileRereadInterval``, so writing a new offset steps the running
    /// node's raw time. Only raw time moves: the guard's monotonic and boot clocks are the machine's, so to the
    /// guard each change is the system clock stepped. A file that is missing, cannot be read or holds no offset in
    /// range is no offset.
    ///
    /// Refused unless the node in `stateDirectory` trusts a development fleet, whatever the file holds, since it
    /// can change at any time.
    ///
    /// - Parameter readings: called with each reading of the file that differs from the one before, the first
    ///   included, outside any lock.
    public static func machine(
      settings: ClockGuardSettings, markWriteInterval: Duration, systemClockOffsetFile path: String,
      inStateDirectory stateDirectory: String,
      readings: @escaping @Sendable (SystemClockOffsetFileReading) -> Void
    ) throws(SystemClockOffsetRefusal) -> NodeClocks {
      try requireDevelopmentTrust(in: stateDirectory)
      return machine(
        system: FileOffsetSystemClock(path: path, readings: readings), settings: settings,
        markWriteInterval: markWriteInterval)
    }
  }

  /// What a read of the offset file found.
  public enum SystemClockOffsetFileReading: Equatable, Sendable {
    /// The file holds this offset, in milliseconds.
    case offset(milliseconds: Int64)
    /// The file holds no offset that can be taken, so there is none.
    case refused(SystemClockOffsetFileProblem)

    /// The offset the reading puts the system clock at, in milliseconds.
    public var milliseconds: Int64 {
      if case .offset(let milliseconds) = self { milliseconds } else { 0 }
    }

    /// Reads the offset file at `path`: one whole number, optionally signed, with any white space around it.
    public init(readingFileAt path: String) {
      guard FileManager.default.fileExists(atPath: path) else {
        self = .refused(.missing)
        return
      }
      guard let contents = FileManager.default.contents(atPath: path) else {
        self = .refused(.unreadable)
        return
      }
      guard
        let text = String(data: contents, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
        let milliseconds = Int64(text)
      else {
        self = .refused(.notANumber)
        return
      }
      guard NodeClocks.systemClockOffsetFileRange.contains(milliseconds) else {
        self = .refused(.outOfRange)
        return
      }
      self = .offset(milliseconds: milliseconds)
    }
  }

  /// Why the offset file gave no offset.
  public enum SystemClockOffsetFileProblem: String, Sendable {
    case missing, unreadable
    case notANumber = "not_a_number"
    case outOfRange = "out_of_range"
  }

  /// The machine's system clock, at the offset its file holds as of its last read.
  private final class FileOffsetSystemClock: WallClock {
    private let path: String
    private let readings: @Sendable (SystemClockOffsetFileReading) -> Void
    private let held = Mutex<(reading: SystemClockOffsetFileReading, readAt: ContinuousClock.Instant)?>(nil)

    init(path: String, readings: @escaping @Sendable (SystemClockOffsetFileReading) -> Void) {
      self.path = path
      self.readings = readings
    }

    func now() -> Date {
      Date().addingTimeInterval(TimeInterval(reading().milliseconds) / 1_000)
    }

    /// The last reading, the file read again first once it is older than the reread interval.
    private func reading() -> SystemClockOffsetFileReading {
      let now = ContinuousClock.now
      if let last = held.withLock({ $0 }),
        last.readAt.duration(to: now) < NodeClocks.systemClockOffsetFileRereadInterval
      {
        return last.reading
      }
      let reading = SystemClockOffsetFileReading(readingFileAt: path)
      let changed = held.withLock { held -> Bool in
        defer { held = (reading, now) }
        return held?.reading != reading
      }
      if changed { readings(reading) }
      return reading
    }
  }
#endif

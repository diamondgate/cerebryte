import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteStorage

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// A debug build's worker can read its system clock at an offset held in a file, which it reads again while it runs,
// to step a running process's clock without changing the machine's (docs/operations.md, "Clock faults in
// development").

/// A state directory holding a development fleet's trust, and the offset file in it.
private func developmentDirectory() throws -> (TemporaryDirectory, String) {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  return (directory, directory.path + "/clock-offset")
}

private func write(_ text: String, to path: String) throws {
  try Data(text.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
}

/// The readings a clock reported, kept.
private final class Readings: Sendable {
  private let kept = Mutex<[SystemClockOffsetFileReading]>([])
  var all: [SystemClockOffsetFileReading] { kept.withLock { $0 } }
  @Sendable func record(_ reading: SystemClockOffsetFileReading) { kept.withLock { $0.append(reading) } }
}

private func clocks(
  file path: String, in directory: String, readings: Readings = Readings()
) throws -> NodeClocks {
  try NodeClocks.machine(
    settings: .defaults, markWriteInterval: ClockGuard.workerMarkWriteInterval, systemClockOffsetFile: path,
    inStateDirectory: directory, readings: readings.record)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("-600000", .offset(milliseconds: -600_000)), (" 300000\n", .offset(milliseconds: 300_000)),
    ("+5", .offset(milliseconds: 5)), ("0", .offset(milliseconds: 0)),
    ("\(NodeClocks.systemClockOffsetFileRange.upperBound)", .offset(milliseconds: 315_360_000_000)),
    ("\(NodeClocks.systemClockOffsetFileRange.lowerBound - 1)", .refused(.outOfRange)),
    ("\(Int64.max)", .refused(.outOfRange)), ("", .refused(.notANumber)), ("1.5", .refused(.notANumber)),
    ("600 s", .refused(.notANumber)), ("99999999999999999999", .refused(.notANumber)),
  ] as [(String, SystemClockOffsetFileReading)])
func theFileIsReadAsWholeMilliseconds(_ text: String, expected: SystemClockOffsetFileReading) throws {
  let (directory, path) = try developmentDirectory()
  try write(text, to: path)
  #expect(SystemClockOffsetFileReading(readingFileAt: path) == expected)
  _ = directory
}

@Test(.timeLimit(.minutes(1))) func aMissingFileIsNoOffset() throws {
  let (directory, path) = try developmentDirectory()
  #expect(SystemClockOffsetFileReading(readingFileAt: path) == .refused(.missing))
  #expect(SystemClockOffsetFileReading.refused(.missing).milliseconds == 0)
  _ = directory
}

/// The file is read while the clock guard holds its lock, so nothing but a regular file is read, and none past its
/// first 64 bytes: a pipe nothing writes to, which a read would wait on, a directory, and a symbolic link, even to a
/// file holding an offset, are each no offset, as is a file too long to be one, at once.
@Test(.timeLimit(.minutes(1))) func onlyARegularFileOfAtMost64BytesIsRead() throws {
  let (directory, path) = try developmentDirectory()
  let pipe = directory.path + "/pipe"
  #expect(mkfifo(pipe, 0o600) == 0)
  #expect(SystemClockOffsetFileReading(readingFileAt: pipe) == .refused(.notARegularFile))
  #expect(SystemClockOffsetFileReading(readingFileAt: directory.path) == .refused(.notARegularFile))
  try write("-600000", to: path)
  let link = directory.path + "/link"
  try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
  #expect(SystemClockOffsetFileReading(readingFileAt: link) == .refused(.notARegularFile))
  try write(String(repeating: " ", count: 57) + "-600000", to: path)
  #expect(SystemClockOffsetFileReading(readingFileAt: path) == .offset(milliseconds: -600_000))
  try write(String(repeating: " ", count: 58) + "-600000", to: path)
  #expect(SystemClockOffsetFileReading(readingFileAt: path) == .refused(.notANumber))
  try write(String(repeating: "0", count: 1 << 20), to: path)
  #expect(SystemClockOffsetFileReading(readingFileAt: path) == .refused(.notANumber))
}

@Test(.timeLimit(.minutes(1))) func theRangeIsTenYearsEitherWayInMilliseconds() {
  #expect(NodeClocks.systemClockOffsetFileRange == -315_360_000_000...315_360_000_000)
}

/// Writing a new offset steps the running clock's raw time once the file is read again; its monotonic clock is the
/// machine's throughout. Each reading that differs from the one before is reported once, a garbled file as no
/// offset.
@Test(.timeLimit(.minutes(1))) func writingTheFileStepsTheRunningClock() async throws {
  let (directory, path) = try developmentDirectory()
  let readings = Readings()
  let database = try StateDatabase.open(clockNodeKind, in: directory.path, at: wholeSeconds(Date()))
  try write("0", to: path)
  let clockGuard = try clocks(file: path, in: directory.path, readings: readings).clockGuard(on: database)
  let raw = { wholeSeconds(clockGuard.rawClock.now()) - wholeSeconds(Date()) }
  #expect((-1...0).contains(raw()))
  try write("-600000", to: path)
  try await eventually { raw() <= -599 }
  #expect((-601...(-599)).contains(raw()))
  try write("not an offset", to: path)
  try await eventually { raw() >= -1 }
  try write("300000", to: path)
  try await eventually { raw() >= 299 }
  #expect((299...301).contains(raw()))
  #expect(clockGuard.elapsed < .seconds(60))
  #expect(
    readings.all == [
      .offset(milliseconds: 0), .offset(milliseconds: -600_000), .refused(.notANumber),
      .offset(milliseconds: 300_000),
    ])
}

/// The file can change at any time, so a clock reading it is refused under any trust but a development fleet's,
/// whatever it holds, and with none.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
func anOffsetFileIsRefusedUnlessTheTrustIsADevelopmentFleets(trust: Fleet.Trust?) throws {
  let directory = try TemporaryDirectory()
  if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
  let path = directory.path + "/clock-offset"
  try write("0", to: path)
  #expect(throws: SystemClockOffsetRefusal.self) { try clocks(file: path, in: directory.path) }
  #expect(
    SystemClockOffsetRefusal.productionTrust.description(of: "--clock-offset-file")
      == "--clock-offset-file is for development fleets only; this node trusts a production fleet")
}

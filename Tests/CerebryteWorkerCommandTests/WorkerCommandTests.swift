import ArgumentParser
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteScrape
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker
@testable import cerebryte_worker

/// The settings by the names they are configured, logged and refused by: every stored property of the safety
/// limits and alert thresholds, which `settings` must list in full.
private let settingNames =
  WorkerAlertThresholds.standard.settings.map(\.name) + WorkerLimits.standard.settings.map(\.name)

private func settings(of run: Run) throws -> [String: Int64] {
  Dictionary(
    uniqueKeysWithValues: try run.alertThresholds.settings + run.limits.settings.map { ($0.name, $0.value) })
}

private func storedPropertyNames(of value: Any) -> [String] {
  Mirror(reflecting: value).children.compactMap(\.label).map { label in
    label.reduce(into: "") { name, character in
      name += character.isUppercase ? "_" + character.lowercased() : String(character)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func everyStoredSettingIsListed() {
  #expect(
    storedPropertyNames(of: WorkerAlertThresholds.standard)
      == WorkerAlertThresholds.standard.settings.map(\.name))
  #expect(storedPropertyNames(of: WorkerLimits.standard) == WorkerLimits.standard.settings.map(\.name))
}

/// Every safety limit and alert threshold has an option named as it is logged, listed in the help, and each
/// reaches the settings the worker runs with, changing only its own.
@Test(.timeLimit(.minutes(1)), arguments: settingNames)
func everySettingHasAnOptionThatReachesTheWorker(name: String) throws {
  let option = "--" + name.replacing("_", with: "-")
  #expect(Run.helpMessage(columns: 400).contains(option))
  let defaults = try settings(of: try Run.parse(["--state-dir", "/private/tmp/worker"]))
  let standard = try #require(defaults[name])
  // One step from the default, whichever way stays in range.
  let run =
    try (try? Run.parse(["--state-dir", "/private/tmp/worker", option, "\(standard + 1)"]))
    ?? Run.parse(["--state-dir", "/private/tmp/worker", option, "\(standard - 1)"])
  let changed: Int64 = try #require(try settings(of: run)[name])
  #expect(changed != standard)
  var expected = defaults
  expected[name] = changed
  #expect(try settings(of: run) == expected)
}

@Test(.timeLimit(.minutes(1))) func theStateDirectoryCoordinatorAndReserveReachTheWorker() throws {
  let run = try Run.parse([
    "--state-dir", "/private/tmp/worker", "--coordinator", "http://127.0.0.1:24000",
    "--system-reserve-bytes", "8589934592",
  ])
  #expect(run.state.stateDir == "/private/tmp/worker")
  #expect(try run.coordinatorAddress == CoordinatorAddress("http://127.0.0.1:24000"))
  #expect(run.systemReserveBytes == 8 << 30)
}

/// A coordinator on another host is named by its address, as one on this host is.
@Test(.timeLimit(.minutes(1)), arguments: ["http://192.168.1.5:23732", "http://[2001:db8::10]:23732"])
func aCoordinatorBeyondThisHostReachesTheWorker(address: String) throws {
  let run = try Run.parse(["--state-dir", "/private/tmp/worker", "--coordinator", address])
  #expect(try run.coordinatorAddress.url.absoluteString == address)
}

@Test(.timeLimit(.minutes(1))) func withoutOptionsTheWorkerRunsWithTheDefaults() throws {
  let run = try Run.parse(["--state-dir", "/private/tmp/worker"])
  #expect(try run.coordinatorAddress == CoordinatorAddress(CoordinatorAddress.standard))
  #expect(run.systemReserveBytes == nil)
  #expect(try run.alertThresholds == .standard)
  #expect(try run.limits == .standard)
}

/// A setting outside its range, a coordinator not named by an IP address, or a relative state directory refuses the command
/// before anything is opened, naming what is wrong.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["--fenced-attempts-count", "0"], "fenced_attempts_count is 0; it must be from 1 to 100"),
    (
      ["--claim-wait-maximum-seconds", "56"], "claim_wait_maximum_seconds is 56; it must be from 10 to 55"
    ),
    (
      ["--stale-roster-session-maximum-age-seconds", "43201"],
      "stale_roster_session_maximum_age_seconds is 43201; it must be from 300 to 43200"
    ),
    (
      ["--session-reopen-margin-seconds", "4"], "session_reopen_margin_seconds is 4; it must be from 5 to 300"
    ),
    (["--session-close-retries", "6"], "session_close_retries is 6; it must be from 0 to 5"),
    (
      ["--coordinator", "http://localhost:23732"],
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: localhost is not "
        + "one (names, localhost among them, are refused)"
    ),
    (["--coordinator", "https://192.168.1.5:23732"], "the coordinator address must be an http:// URL"),
    (["--system-reserve-bytes=-1"], "--system-reserve-bytes must not be negative."),
    // A step of up to 1 060 ms can go unseen by the estimate: 1 000 ms, plus 500 ppm of 8 heartbeats' 120 s.
    (
      ["--clock-offset-restart-floor-milliseconds", "1000", "--clock-offset-refuse-milliseconds", "1000"],
      "clock_offset_refuse_milliseconds is 1000; it must be from 1061 to 60000"
    ),
  ])
func anInvalidSettingIsRefusedByName(arguments: [String], message: String) {
  #expect {
    try Run.parse(["--state-dir", "/private/tmp/worker"] + arguments)
  } throws: { error in
    Run.message(for: error) == message
  }
}

/// Without the options the clock guard runs on its defaults; each of its settings is an option of its name in
/// dashes, taken at each end of its range and refused, naming it and its range, just outside it.
@Test(.timeLimit(.minutes(1))) func withoutTheOptionsTheClockSettingsAreTheDefaults() throws {
  #expect(try Run.parse(["--state-dir", "/private/tmp/worker"]).clockGuard.settings == .defaults)
  let defaults = ClockGuardSettings.defaults
  #expect(
    [
      defaults.backwardsLimitSeconds, defaults.stepSettleSeconds, defaults.driftDrainPPM,
      defaults.readSpreadMilliseconds,
    ] == [5, 120, 500, 10])
}

@Test(.timeLimit(.minutes(1)), arguments: ClockGuardSettings.settings)
func aClockSettingInRangeIsTaken(setting: ClockGuardSettings.Setting) throws {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Run.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let parsed = try Run.parse(["--state-dir", "/private/tmp/worker"] + [option, "\(value)"])
    #expect(parsed.clockGuard.settings[keyPath: setting.keyPath] == value)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ClockGuardSettings.settings)
func aClockSettingOutOfRangeIsRefused(setting: ClockGuardSettings.Setting) {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Run.parse(["--state-dir", "/private/tmp/worker"] + ["\(option)=\(value)"])
    } throws: { error in
      Run.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

/// The clock options given reach the guard the command starts with, not only the parsed options.
@Test(.timeLimit(.minutes(1))) func theClockSettingsGivenReachTheGuard() throws {
  let state = ["--state-dir", "/private/tmp/worker"]
  let parsed = try Run.parse(
    state + [
      "--clock-backwards-limit-seconds", "10", "--clock-step-settle-seconds", "600",
      "--clock-drift-drain-ppm", "250", "--clock-read-spread-milliseconds", "20",
    ])
  var expected = ClockGuardSettings()
  expected.backwardsLimitSeconds = 10
  expected.stepSettleSeconds = 600
  expected.driftDrainPPM = 250
  expected.readSpreadMilliseconds = 20
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(try parsed.clocks.clockGuard(on: database).settings == expected)
  let other = try TemporaryDirectory()
  let defaults = try StateDatabase.open(WorkerDatabase.kind, in: other.path, at: Fleet.start)
  #expect(try Run.parse(state).clocks.clockGuard(on: defaults).settings == .defaults)
}

// MARK: - clock offset, development only

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheClockHasNoOffsetAndTheOptionIsHidden() throws {
  #expect(try Run.parse(stateDir).clockGuard.systemClockOffsetSeconds == 0)
  // The clock offset's other settings are not hidden; this one, and its help, are.
  let help = Run.helpMessage(columns: 400)
  #expect(!help.contains("clock-offset-seconds"))
  #expect(!help.contains("Development only"))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    NodeClocks.systemClockOffsetRange.lowerBound, -1, 3_600, NodeClocks.systemClockOffsetRange.upperBound,
  ])
func aClockOffsetInRangeMovesTheRawClock(offset: Int64) throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-seconds", "\(offset)"])
  #expect(parsed.clockGuard.systemClockOffsetSeconds == offset)
  let before = wholeSeconds(Date())
  let raw = wholeSeconds(try parsed.clocks.system.now())
  #expect(raw >= before + offset)
  #expect(raw <= wholeSeconds(Date()) + offset)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    NodeClocks.systemClockOffsetRange.lowerBound - 1, NodeClocks.systemClockOffsetRange.upperBound + 1,
    Int64.min,
  ])
func aClockOffsetOutOfRangeIsRefused(offset: Int64) {
  #expect {
    try Run.parse(stateDir + ["--clock-offset-seconds=\(offset)"])
  } throws: { error in
    Run.message(for: error) == "clock_offset_seconds is \(offset); it must be from -315360000 to 315360000"
  }
}

@Test(.timeLimit(.minutes(1))) func aClockOffsetIsTakenUnderADevelopmentFleetAndLogged() throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-seconds", "3600"])
  _ = try parsed.clocks
  let log = CapturedLog()
  parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
  let changed = log.entries("worker_setting_changed")
  #expect(changed.count == 1)
  #expect(changed.first?.level == .warning)
  #expect(changed.first?.metadata == ["setting": "clock_offset_seconds", "value": "3600", "default": "0"])
}

/// The clocks cannot be built at an offset under any trust but a development fleet's, or with none, as a
/// worker not yet enrolled holds.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
func aClockOffsetIsRefusedUnlessTheTrustIsADevelopmentFleets(trust: Fleet.Trust?) throws {
  let directory = try TemporaryDirectory()
  if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
  let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-seconds", "-3600"])
  #expect {
    try parsed.clocks
  } throws: { error in
    Run.message(for: error).contains("for development fleets only")
  }
}

/// Refused before anything is opened: the state directory is left as it was, with no database or token made.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
func aStartAtAClockOffsetUnderAnyOtherTrustCreatesNoState(trust: Fleet.Trust?) async throws {
  let directory = try TemporaryDirectory()
  if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let parsed = try Run.parse(
    ["--state-dir", directory.path, "--clock-offset-seconds", "5", "--metrics-listen", "127.0.0.1:1"])
  await #expect {
    try await parsed.run()
  } throws: { error in
    Run.message(for: error).contains("for development fleets only")
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

@Test(.timeLimit(.minutes(1))) func theClockOffsetFileIsHiddenAndTakenUnderADevelopmentFleet() throws {
  let help = Run.helpMessage(columns: 400)
  #expect(!help.contains("clock-offset-file"))
  #expect(try Run.parse(stateDir).clockGuard.systemClockOffsetFile == nil)
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let file = directory.path + "/clock-offset"
  try Data("-600000".utf8).write(to: URL(fileURLWithPath: file))
  let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-file", file])
  #expect(parsed.clockGuard.systemClockOffsetFile == file)
  let raw = wholeSeconds(try parsed.clocks.system.now()) - wholeSeconds(Date())
  #expect((-601...(-599)).contains(raw))
  let log = CapturedLog()
  parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
  #expect(
    log.entries("worker_setting_changed").map(\.metadata) == [
      ["setting": "clock_offset_file", "value": "set", "default": "none"]
    ])
}

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
func theClockOffsetFileIsRefusedUnlessTheTrustIsADevelopmentFleets(trust: Fleet.Trust?) throws {
  let directory = try TemporaryDirectory()
  if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
  let parsed = try Run.parse(
    ["--state-dir", directory.path, "--clock-offset-file", directory.path + "/clock-offset"])
  #expect {
    try parsed.clocks
  } throws: { error in
    Run.message(for: error).hasPrefix("--clock-offset-file is for development fleets only")
  }
}

@Test(.timeLimit(.minutes(1))) func theClockOffsetFileAndSecondsCannotBothBeGiven() {
  #expect {
    try Run.parse(stateDir + ["--clock-offset-seconds", "5", "--clock-offset-file", "/tmp/clock-offset"])
  } throws: { error in
    Run.message(for: error) == "clock_offset_file and clock_offset_seconds cannot both be given"
  }
}

/// Each new reading of the file is logged: the offset it gives at info, a file that gives none as a warning.
@Test(.timeLimit(.minutes(1))) func eachReadingOfTheClockOffsetFileIsLogged() {
  let log = CapturedLog()
  ClockGuardOptions.logSystemClockOffsetFile(.offset(milliseconds: -600_000), to: log.logger)
  ClockGuardOptions.logSystemClockOffsetFile(.refused(.notANumber), to: log.logger)
  #expect(log.all.map(\.message) == ["clock_offset_file_read", "clock_offset_file_refused"])
  #expect(log.all.map(\.level) == [.info, .warning])
  #expect(log.all.map(\.metadata) == [["offset_milliseconds": "-600000"], ["reason": "not_a_number"]])
}

@Test(.timeLimit(.minutes(1))) func noClockOffsetIsNeitherCheckedNorLogged() throws {
  let directory = try TemporaryDirectory()
  let parsed = try Run.parse(["--state-dir", directory.path])
  _ = try parsed.clocks
  let log = CapturedLog()
  parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
  #expect(log.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func theStateDirectoryMustBeAbsolute() {
  #expect(throws: (any Error).self) { try Run.parse(["--state-dir", "worker"]) }
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "worker", "--bundle", "-", "--node-id", "mac-1"])
  }
}

/// A hardware key and a remote confirmation unless each is asked for otherwise, explicitly; never inferred.
@Test(.timeLimit(.minutes(1))) func enrollDefaultsToAHardwareKeyAndARemoteConfirmation() throws {
  let base = ["--state-dir", "/private/tmp/worker", "--bundle", "-", "--node-id", "mac-10"]
  let plain = try Enroll.parse(base)
  #expect(!plain.softwareKey)
  #expect(!plain.confirmedAtConsole)
  #expect(plain.waitSeconds == 120)
  let chosen = try Enroll.parse(base + ["--software-key", "--confirmed-at-console"])
  #expect(chosen.softwareKey)
  #expect(chosen.confirmedAtConsole)
}

@Test(.timeLimit(.minutes(1))) func enrollRefusesANodeIdThatIsNotARosterName() {
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "/private/tmp/worker", "--bundle", "-", "--node-id", "mac 10"])
  }
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "worker", "--bundle", "-", "--node-id", "mac-10"])
  }
}

// MARK: - The scrape listener

private let stateDir = ["--state-dir", "/private/tmp/worker"]

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheWorkerHasNoScrapeListener() throws {
  let run = try Run.parse(stateDir)
  #expect(run.metricsListen == nil)
  #expect(run.scrapeSettings == ScrapeSettings())
  #expect(Run.helpMessage(columns: 400).contains("--metrics-listen"))
}

@Test(.timeLimit(.minutes(1))) func theWorkersScrapeListenerTakesALoopbackAddress() throws {
  let run = try Run.parse(stateDir + ["--metrics-listen", "127.0.0.1:9465"])
  #expect(run.metricsListen == (try ScrapeAddress(parsing: "127.0.0.1:9465")))
  #expect(try Run.parse(stateDir + ["--metrics-listen", "[::1]:9465"]).metricsListen?.host == "::1")
}

/// The address is the listener's own check, parsed as the option is read: off loopback, or not in the form, the
/// command is refused before anything is opened.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["0.0.0.0:9465", "192.168.1.10:9465", "localhost:9465", "[::]:9465", "127.0.0.1", "127.0.0.1:0"])
func aWorkerScrapeAddressItCannotTakeIsRefused(address: String) throws {
  let refusal = try #require(throws: ScrapeAddress.Refusal.self) { try ScrapeAddress(parsing: address) }
  #expect {
    try Run.parse(stateDir + ["--metrics-listen", address])
  } throws: { error in
    Run.message(for: error)
      == "The value '\(address)' is invalid for '--metrics-listen <address:port>': \(refusal.reason)"
  }
}

/// The coordinator's own address is not the worker's to listen on: while the coordinator is down, a worker bound
/// there would answer the worker's own requests, and take the coordinator's port when it comes back.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([] as [String], "127.0.0.1:23732"),
    (["--coordinator", "http://[::1]:24000"], "[::1]:24000"),
  ])
func aWorkerScrapeListenerOnTheCoordinatorsAddressIsRefused(options: [String], address: String) {
  #expect {
    try Run.parse(stateDir + options + ["--metrics-listen", address])
  } throws: { error in
    Run.message(for: error).hasPrefix(
      "--metrics-listen is \(address), the coordinator's own address and port")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ScrapeSettings.settings.map(\.name))
func aWorkerScrapeSettingIsTakenInItsRangeAndRefusedOutside(name: String) throws {
  let setting = try #require(ScrapeSettings.settings.first { $0.name == name })
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Run.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    #expect(try Run.parse(stateDir + [option, "\(value)"]).scrapeSettings[keyPath: setting.keyPath] == value)
  }
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Run.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Run.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

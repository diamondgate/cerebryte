import ArgumentParser
import CerebryteDeviceEnrollment
import CerebryteScrape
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

@Test(.timeLimit(.minutes(1))) func withoutOptionsTheWorkerRunsWithTheDefaults() throws {
  let run = try Run.parse(["--state-dir", "/private/tmp/worker"])
  #expect(try run.coordinatorAddress == CoordinatorAddress(CoordinatorAddress.standard))
  #expect(run.systemReserveBytes == nil)
  #expect(try run.alertThresholds == .standard)
  #expect(try run.limits == .standard)
}

/// A setting outside its range, a coordinator off this host, or a relative state directory refuses the command
/// before anything is opened, naming what is wrong.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["--fenced-attempts-count", "0"], "fenced_attempts_count is 0; it must be from 1 to 100"),
    (
      ["--claim-wait-maximum-seconds", "56"], "claim_wait_maximum_seconds is 56; it must be from 10 to 55"
    ),
    (
      ["--coordinator", "http://192.168.1.5:23732"],
      "the coordinator must be on this host: 192.168.1.5 is not a loopback address (use 127.0.0.1 or [::1])"
    ),
    (["--system-reserve-bytes=-1"], "--system-reserve-bytes must not be negative."),
  ])
func anInvalidSettingIsRefusedByName(arguments: [String], message: String) {
  #expect {
    try Run.parse(["--state-dir", "/private/tmp/worker"] + arguments)
  } throws: { error in
    Run.message(for: error) == message
  }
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

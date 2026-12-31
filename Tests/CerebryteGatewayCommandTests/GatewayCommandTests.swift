import ArgumentParser
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebrytePreflight
import CerebryteProtocol
import CerebryteScrape
import CerebryteStorage
import CerebryteTestSupport
import CryptoKit
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteGateway
@testable import cerebryte_gateway

// `cerebryte-gateway`: its options, and the refusals of `enroll` and `run`, in process. No test runs a program,
// reads a setting of this Mac or reaches a coordinator.

private let routes = ["--routes-file", "/private/tmp/routes.json"]
private let stateDir = ["--state-dir", "/private/tmp/gateway"] + routes

/// A route of a routes file the gateway takes, named `name`.
private func route(_ name: String) -> String {
  #"{"name":"\#(name)","dialect":"anthropic-messages","model":"model-large","max_tokens":1024,"#
    + #""prices":{"input":1,"output":2,"cache_write":3,"cache_read":4},"versions":["2023-06-01"],"betas":[]}"#
}

private func settings(of run: Run) -> [String: Int64] {
  Dictionary(uniqueKeysWithValues: run.settings.values.map { ($0.name, $0.value) })
}

/// What a test logger was given.
private final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var logLevel: Logger.Level = .trace

  var messages: [String] { entries.withLock { $0.map(\.message) } }

  func entries(_ message: String) -> [Logger.Metadata] {
    entries.withLock { $0.filter { $0.message == message }.map(\.metadata) }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.message.description, event.metadata ?? [:])) }
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// Text a command wrote on standard error.
private final class Printed: Sendable {
  private let text = Mutex("")
  var all: String { text.withLock { $0 } }
  func write(_ more: String) { text.withLock { $0 += more } }
}

@Test(.timeLimit(.minutes(1))) func theSubcommandsArePreflightEnrollRunAndCredential() {
  let subcommands = GatewayCommand.configuration.subcommands
  #expect(subcommands.count == 4)
  #expect(subcommands.contains { $0 == Preflight.self })
  #expect(subcommands.contains { $0 == Enroll.self })
  #expect(subcommands.contains { $0 == Run.self })
  #expect(subcommands.contains { $0 == Credential.self })
  let credential = Credential.configuration.subcommands
  #expect(credential.count == 2)
  #expect(credential.contains { $0 == SetCredential.self })
  #expect(credential.contains { $0 == RemoveCredential.self })
}

/// Every setting has an option named as it is logged, listed in the help, and each reaches the settings the gateway
/// runs with, changing only its own.
@Test(.timeLimit(.minutes(1)), arguments: GatewaySettings().values.map(\.name))
func everySettingHasAnOptionThatReachesTheGateway(name: String) throws {
  let option = "--" + name.replacing("_", with: "-")
  #expect(Run.helpMessage(columns: 400).contains(option))
  let defaults = settings(of: try Run.parse(stateDir))
  let standard = try #require(defaults[name])
  // One step from the default, whichever way stays in range.
  let run =
    try (try? Run.parse(stateDir + [option, "\(standard + 1)"]))
    ?? Run.parse(stateDir + [option, "\(standard - 1)"])
  let changed = try #require(settings(of: run)[name])
  #expect(changed != standard)
  var expected = defaults
  expected[name] = changed
  #expect(settings(of: run) == expected)
}

@Test(.timeLimit(.minutes(1))) func withoutOptionsTheGatewayRunsWithTheDefaults() throws {
  let run = try Run.parse(stateDir)
  #expect(run.settings == GatewaySettings())
  #expect(run.routesFile == "/private/tmp/routes.json")
  #expect(try run.coordinatorAddress == CoordinatorAddress(CoordinatorAddress.standard))
}

/// A setting outside its range is refused by its name and range, before anything is opened; a range that rests on
/// another setting is the one that setting gives.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("--roster-refresh-seconds=29", "roster_refresh_seconds is 29; it must be from 30 to 3600"),
    ("--link-exchanges-in-flight=7", "link_exchanges_in_flight is 7; it must be from 8 to 1024"),
    ("--link-exchanges-in-flight=1025", "link_exchanges_in_flight is 1025; it must be from 8 to 1024"),
    ("--link-retry-initial-seconds=0", "link_retry_initial_seconds is 0; it must be from 1 to 30"),
    ("--link-retry-initial-seconds=31", "link_retry_initial_seconds is 31; it must be from 1 to 30"),
    ("--link-retry-max-seconds=9", "link_retry_max_seconds is 9; it must be from 10 to 600"),
    ("--link-retry-max-seconds=601", "link_retry_max_seconds is 601; it must be from 10 to 600"),
    (
      "--link-retry-initial-seconds=20 --link-retry-max-seconds=19",
      "link_retry_max_seconds is 19; it must be from 20 to 600"
    ),
    ("--link-down-alert-seconds=59", "link_down_alert_seconds is 59; it must be from 60 to 3600"),
    ("--link-down-alert-seconds=3601", "link_down_alert_seconds is 3601; it must be from 60 to 3600"),
    ("--link-retry-stopped-seconds=299", "link_retry_stopped_seconds is 299; it must be from 300 to 3600"),
    ("--link-retry-stopped-seconds=3601", "link_retry_stopped_seconds is 3601; it must be from 300 to 3600"),
    ("--sessions-per-identity=1", "sessions_per_identity is 1; it must be from 2 to 16"),
    ("--clock-step-settle-seconds=3601", "clock_step_settle_seconds is 3601; it must be from 30 to 3600"),
    (
      "--model-reply-max-bytes=1048575",
      "model_reply_max_bytes is 1048575; it must be from 1048576 to 134217728"
    ),
    (
      "--model-reply-max-bytes=134217729",
      "model_reply_max_bytes is 134217729; it must be from 1048576 to 134217728"
    ),
    ("--model-streams-per-identity=0", "model_streams_per_identity is 0; it must be from 1 to 16"),
    ("--model-streams-per-identity=17", "model_streams_per_identity is 17; it must be from 1 to 16"),
    ("--model-streams-total=0", "model_streams_total is 0; it must be from 1 to 64"),
    ("--model-streams-total=65", "model_streams_total is 65; it must be from 1 to 64"),
    (
      "--model-reply-retention-seconds=119",
      "model_reply_retention_seconds is 119; it must be from 120 to 3600"
    ),
    (
      "--model-reply-retention-seconds=3601",
      "model_reply_retention_seconds is 3601; it must be from 120 to 3600"
    ),
    ("--model-reply-abandon-seconds=29", "model_reply_abandon_seconds is 29; it must be from 30 to 600"),
    ("--model-reply-abandon-seconds=601", "model_reply_abandon_seconds is 601; it must be from 30 to 600"),
    (
      "--model-request-retention-seconds=364",
      "model_request_retention_seconds is 364; it must be from 365 to 34560000"
    ),
    (
      "--model-request-retention-seconds=34560001",
      "model_request_retention_seconds is 34560001; it must be from 365 to 34560000"
    ),
    (
      "--model-request-retention-seconds=419 --clock-backwards-limit-seconds=60",
      "model_request_retention_seconds is 419; it must be from 420 to 34560000"
    ),
    (
      "--model-retained-bytes=33554431",
      "model_retained_bytes is 33554431; it must be from 33554432 to 1073741824"
    ),
    (
      "--model-retained-bytes=1073741825",
      "model_retained_bytes is 1073741825; it must be from 33554432 to 1073741824"
    ),
    (
      "--model-reply-max-bytes=67108865",
      "model_retained_bytes is 67108864; it must be from 67108865 to 1073741824"
    ),
    ("--model-request-max-seconds=59", "model_request_max_seconds is 59; it must be from 60 to 3600"),
    ("--model-request-max-seconds=3601", "model_request_max_seconds is 3601; it must be from 60 to 3600"),
    ("--model-request-idle-seconds=29", "model_request_idle_seconds is 29; it must be from 30 to 600"),
    ("--model-request-idle-seconds=601", "model_request_idle_seconds is 601; it must be from 30 to 600"),
    ("--model-starts-per-minute=0", "model_starts_per_minute is 0; it must be from 1 to 600"),
    ("--model-starts-per-minute=601", "model_starts_per_minute is 601; it must be from 1 to 600"),
    ("--model-usage-reads-per-minute=0", "model_usage_reads_per_minute is 0; it must be from 1 to 120"),
    ("--model-usage-reads-per-minute=121", "model_usage_reads_per_minute is 121; it must be from 1 to 120"),
    ("--model-usage-retention-months=1", "model_usage_retention_months is 1; it must be from 2 to 120"),
    ("--model-usage-retention-months=121", "model_usage_retention_months is 121; it must be from 2 to 120"),
    (
      "--model-fleet-budget-alert-percent=0",
      "model_fleet_budget_alert_percent is 0; it must be from 1 to 100"
    ),
    (
      "--model-fleet-budget-alert-percent=101",
      "model_fleet_budget_alert_percent is 101; it must be from 1 to 100"
    ),
    (
      "--model-budget-device-daily-usd=0",
      "model_budget_device_daily_usd is 0; it must be from 1 to 100000, or unlimited"
    ),
    (
      "--model-budget-device-daily-usd=100001",
      "model_budget_device_daily_usd is 100001; it must be from 1 to 100000, or unlimited"
    ),
    (
      "--model-budget-device-monthly-usd=0",
      "model_budget_device_monthly_usd is 0; it must be from 1 to 1000000, or unlimited"
    ),
    (
      "--model-budget-device-monthly-usd=1000001",
      "model_budget_device_monthly_usd is 1000001; it must be from 1 to 1000000, or unlimited"
    ),
    (
      "--model-budget-fleet-monthly-usd=0",
      "model_budget_fleet_monthly_usd is 0; it must be from 1 to 10000000, or unlimited"
    ),
    (
      "--model-budget-fleet-monthly-usd=10000001",
      "model_budget_fleet_monthly_usd is 10000001; it must be from 1 to 10000000, or unlimited"
    ),
  ])
func aSettingOutOfRangeIsRefusedByName(argument: String, message: String) {
  #expect {
    try Run.parse(stateDir + argument.split(separator: " ").map(String.init))
  } throws: { error in
    Run.message(for: error) == message
  }
}

/// Each budget has an option, listed in the help with its default, taking whole USD or `unlimited`, and reaching the
/// settings the gateway runs with, changing only its own; anything else is refused.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("model-budget-device-daily-usd", \GatewaySettings.modelBudgetDeviceDailyUSD, "10"),
    ("model-budget-device-monthly-usd", \GatewaySettings.modelBudgetDeviceMonthlyUSD, "100"),
    ("model-budget-fleet-monthly-usd", \GatewaySettings.modelBudgetFleetMonthlyUSD, "300"),
  ] as [(String, WritableKeyPath<GatewaySettings, Int64?> & Sendable, String)])
func eachBudgetIsWholeUSDOrUnlimited(
  option: String, setting: WritableKeyPath<GatewaySettings, Int64?> & Sendable, standard: String
) throws {
  let help = Run.helpMessage(columns: 400)
  #expect(help.contains("--\(option) <\(option)>"))
  #expect(help.contains("or unlimited. (default: \(standard))"))
  for (argument, value) in [("1", Int64?.some(1)), ("unlimited", nil), (standard, Int64(standard))] {
    var expected = GatewaySettings()
    expected[keyPath: setting] = value
    #expect(try Run.parse(stateDir + ["--" + option, argument]).settings == expected, "\(argument)")
  }
  for argument in ["", "ten", "1.5", "Unlimited", "none", "-unlimited", " 1", "0x10"] {
    #expect(throws: (any Error).self, "\(argument)") { try Run.parse(stateDir + ["--" + option, argument]) }
  }
}

@Test(.timeLimit(.minutes(1))) func theStateDirectoryAndRoutesFileMustBeAbsoluteAndTheRoutesFileGiven() {
  #expect(throws: (any Error).self) { try Run.parse(["--state-dir", "gateway"] + routes) }
  #expect(throws: (any Error).self) { try Run.parse(["--state-dir", "/private/tmp/gateway"]) }
  #expect(throws: (any Error).self) {
    try Run.parse(["--state-dir", "/private/tmp/gateway", "--routes-file", "routes.json"])
  }
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "gateway", "--bundle", "-", "--node-id", "gateway-1"])
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: ["localhost:23732", "http://gateway.example.com:23732", "https://192.0.2.1"])
func aCoordinatorThatIsNotAnAddressIsRefused(address: String) {
  #expect(throws: (any Error).self) { try Run.parse(stateDir + ["--coordinator", address]) }
}

@Test(.timeLimit(.minutes(1))) func enrollRefusesANodeIdThatIsNotARosterName() throws {
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "/private/tmp/gateway", "--bundle", "-", "--node-id", "gateway 1"])
  }
  // The coordinator's own id, refused before anything is read or sent.
  #expect {
    try Enroll.parse(["--state-dir", "/private/tmp/gateway", "--bundle", "-", "--node-id", "coordinator"])
  } throws: { error in
    Enroll.message(for: error) == "--node-id cannot be coordinator: it is the coordinator's own id."
  }
  let plain = try Enroll.parse([
    "--state-dir", "/private/tmp/gateway", "--bundle", "-", "--node-id", "gateway-1",
  ])
  #expect(!plain.softwareKey)
  #expect(!plain.confirmedAtConsole)
}

/// Once preflight passes, `enroll` checks the bundle and hands it over; with no service on the directory to take it
/// up, it stops waiting. A failed check stops it first, with nothing made.
@Test(.timeLimit(.minutes(1))) func enrollHandsTheBundleOverOncePreflightLetsIt() async throws {
  let directory = try TemporaryDirectory()
  let bundle = try EnrollmentScene(fleet: try Fleet(trust: .development)).issue().bundle.line
  let arguments = [
    "--state-dir", directory.path, "--bundle", bundle, "--node-id", "gateway-1", "--wait-seconds", "1",
  ]
  let written = Printed()

  let refused = try Enroll.parse(arguments)
  await #expect(throws: PreflightRefusal.self) {
    try await refused.run(
      preflight: PreflightMac(networkTime: "Network Time: Off\n").system, logger: CapturedLog().logger,
      standardError: written.write)
  }
  #expect(try contents(ofDirectory: directory.path).isEmpty)

  let malformed = try Enroll.parse(
    ["--state-dir", directory.path, "--bundle", "not-a-bundle", "--node-id", "gateway-1"])
  await #expect(throws: ValidationError.self) {
    try await malformed.run(
      preflight: PreflightMac().system, logger: CapturedLog().logger, standardError: written.write)
  }
  #expect(try contents(ofDirectory: directory.path).isEmpty)

  await #expect(throws: EnrollError.notTakenUp) {
    try await Enroll.parse(arguments).run(
      preflight: PreflightMac().system, logger: CapturedLog().logger, standardError: written.write)
  }
  #expect(try contents(ofDirectory: directory.path).keys.contains(EnrollmentFiles.handoffName))
}

/// A trust file that is not a development fleet's refuses the run, logged with its reason, before the database is
/// made.
@Test(.timeLimit(.minutes(1))) func aRunUnderProductionTrustIsRefusedAndMakesNoDatabase() async throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .production).writeTrustFile(in: directory.path)
  let routesFile = directory.file("routes.json")
  try Data(#"{"routes":[\#(route("claude-opus"))]}"#.utf8).write(to: URL(fileURLWithPath: routesFile))
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let log = CapturedLog()
  await #expect(throws: GatewayStartupError.productionTrust) {
    try await Run.parse(["--state-dir", directory.path, "--routes-file", routesFile]).run(logger: log.logger)
  }
  #expect(log.entries("gateway_start_refused") == [["reason": "production_trust"]])
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

/// A routes file that cannot be read, or breaks a rule, refuses the run before the state directory is opened.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (nil, "unreadable"), (#"{"routes":[]}"#, "empty"), (#"{"routes":[\#(route("a*"))]}"#, "invalid_name"),
  ] as [(String?, String)])
func aRoutesFileItCannotTakeRefusesTheRun(body: String?, reason: String) async throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let routesFile = directory.file("routes.json")
  if let body { try Data(body.utf8).write(to: URL(fileURLWithPath: routesFile)) }
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let log = CapturedLog()
  await #expect(throws: RoutesFileRefused(reason: reason)) {
    try await Run.parse(["--state-dir", directory.path, "--routes-file", routesFile]).run(logger: log.logger)
  }
  #expect(log.entries("gateway_start_refused") == [["reason": "routes_refused", "detail": "\(reason)"]])
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

#if DEBUG
  /// The clocks cannot be built at an offset under any trust but a development fleet's, or with none, as a gateway
  /// not yet enrolled holds.
  @Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
  func aClockOffsetIsRefusedUnlessTheTrustIsADevelopmentFleets(trust: Fleet.Trust?) throws {
    let directory = try TemporaryDirectory()
    if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
    let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-seconds", "-3600"] + routes)
    #expect {
      try parsed.clocks
    } throws: { error in
      Run.message(for: error).contains("for development fleets only")
    }
  }

  @Test(.timeLimit(.minutes(1))) func aClockOffsetIsTakenUnderADevelopmentFleetAndLogged() throws {
    let directory = try TemporaryDirectory()
    try Fleet(trust: .development).writeTrustFile(in: directory.path)
    #expect(!Run.helpMessage(columns: 400).contains("--clock-offset-seconds"))
    let parsed = try Run.parse(["--state-dir", directory.path, "--clock-offset-seconds", "3600"] + routes)
    let before = wholeSeconds(Date())
    #expect(wholeSeconds(try parsed.clocks.system.now()) >= before + 3_600)
    let log = CapturedLog()
    parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
    #expect(
      log.entries("gateway_setting_changed") == [
        ["setting": "clock_offset_seconds", "value": "3600", "default": "0"]
      ])
  }
#endif

/// `credential set` seals the line it reads to the gateway's key, never taking it as an argument, and refuses a
/// line that is not a credential; `credential remove` removes both files. Each takes an absolute state directory.
@Test(.timeLimit(.minutes(1))) func theCredentialIsSetFromALineAndRemoved() throws {
  #expect(throws: (any Error).self) { try SetCredential.parse(["--state-dir", "gateway"]) }
  #expect(throws: (any Error).self) { try RemoveCredential.parse(["--state-dir", "gateway"]) }
  #expect(throws: (any Error).self) {
    try SetCredential.parse(["--state-dir", "/private/tmp/gateway", "test-credential-not-real"])
  }
  let command = try GatewayCommand.parseAsRoot(["credential", "set", "--state-dir", "/private/tmp/gateway"])
  #expect(command is SetCredential)
  let directory = try TemporaryDirectory()
  let set = try SetCredential.parse(["--state-dir", directory.path])
  // The key is checked before the value is read: no value is asked for that could not be sealed.
  #expect(throws: CredentialFileError.noKey) {
    try set.run {
      Issue.record("the value was read with no key to seal it to")
      return nil
    }
  }
  try CredentialKeyFile.write(
    blob: Data(repeating: 0x5A, count: 300), publicKey: P256.KeyAgreement.PrivateKey().publicKey,
    at: CredentialFiles.keyPath(in: directory.path))
  #expect(throws: ValidationError.self) { try set.run { nil } }
  #expect(!FileManager.default.fileExists(atPath: CredentialFiles.sealedPath(in: directory.path)))
  let given = try #require(ModelCredential(Data("test-credential-not-real".utf8)))
  // Core dumps are off before the key is checked or the value read, and a refusal to turn them off reads nothing.
  let order = Mutex<[String]>([])
  try set.run(
    hardening: { () throws(GatewayStartupError) in
      try GatewayStartup.disableCoreDumps()
      order.withLock { $0.append("hardened") }
    },
    reading: {
      order.withLock { $0.append("read") }
      return given
    })
  #expect(order.withLock { $0 } == ["hardened", "read"])
  #expect(throws: GatewayStartupError.coreDumps(errno: EPERM)) {
    try set.run(
      hardening: { () throws(GatewayStartupError) in throw .coreDumps(errno: EPERM) },
      reading: {
        Issue.record("the value was read with core dumps on")
        return nil
      })
  }
  #expect(given.headerValue.allSatisfy { $0 == "\0" })
  let sealed = try Data(contentsOf: URL(fileURLWithPath: CredentialFiles.sealedPath(in: directory.path)))
  #expect(sealed.range(of: Data("test-credential-not-real".utf8)) == nil)
  #expect(try directory.mode(of: CredentialFiles.sealedPath(in: directory.path)) == 0o600)
  try RemoveCredential.parse(["--state-dir", directory.path]).run()
  #expect(try contents(ofDirectory: directory.path).isEmpty)
}

/// A terminal and the end a program reads and writes, opened in this process: what is written to `controller` is
/// what was typed, and what is read from it is what the terminal shows.
private final class Terminal: Sendable {
  let controller: Int32
  let device: Int32
  /// Whether `controller` is still open: closed once only, as its number may be another's once it is closed.
  private let isOpen = Mutex(true)

  init() throws {
    var controller: Int32 = -1
    var device: Int32 = -1
    // openpty can fail for a moment while many tests open terminals at once (ENXIO), so it is tried again a while.
    var attempts = 0
    while openpty(&controller, &device, nil, nil, nil) != 0 {
      let code = errno
      attempts += 1
      guard code == ENXIO || code == EAGAIN, attempts < 100 else {
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
      }
      usleep(20_000)
    }
    (self.controller, self.device) = (controller, device)
  }

  deinit {
    hangUp()
    close(device)
  }

  /// Closes the terminal's end that is typed at, as a terminal that hangs up does.
  func hangUp() {
    isOpen.withLock {
      if $0 { close(controller) }
      $0 = false
    }
  }

  /// Everything the terminal shows within `seconds`, until `stop` is seen in it.
  func shown(within seconds: Double, until stop: String? = nil) -> String {
    var shown = [UInt8]()
    let end = Date().addingTimeInterval(seconds)
    var buffer = [UInt8](repeating: 0, count: 256)
    while Date() < end {
      var wait = pollfd(fd: controller, events: Int16(POLLIN), revents: 0)
      guard poll(&wait, 1, 20) > 0 else { continue }
      let count = read(controller, &buffer, buffer.count)
      guard count > 0 else { break }
      shown += buffer[0..<count]
      if let stop, String(decoding: shown, as: UTF8.self).contains(stop) { break }
    }
    return String(decoding: shown, as: UTF8.self)
  }

  func type(_ text: [UInt8]) { _ = text.withUnsafeBytes { write(controller, $0.baseAddress, $0.count) } }
  func type(_ text: String) { type(Array(text.utf8)) }

  /// The terminal's modes, every field of them, to compare: but for `PENDIN`, which is no mode but the terminal's
  /// note that input is to be shown again, set whenever its line handling is turned on and cleared at the next read.
  var modes: [UInt64] {
    var settings = termios()
    guard tcgetattr(device, &settings) == 0 else { return [] }
    settings.c_lflag &= ~tcflag_t(PENDIN)
    let flags = [settings.c_iflag, settings.c_oflag, settings.c_cflag, settings.c_lflag].map { UInt64($0) }
    let keys = withUnsafeBytes(of: settings.c_cc) { $0.map { UInt64($0) } }
    return flags + keys + [UInt64(settings.c_ispeed), UInt64(settings.c_ospeed)]
  }

  var echoes: Bool {
    var settings = termios()
    return tcgetattr(device, &settings) == 0 && settings.c_lflag & tcflag_t(ECHO) != 0
  }

  /// How many bytes typed are left for whatever reads the terminal next: read, and so taken, with its line handling
  /// off, as with it on only whole lines are, and no wait, then the handling put back.
  var unread: Int {
    var settings = termios()
    guard tcgetattr(device, &settings) == 0 else { return -1 }
    var raw = settings
    raw.c_lflag &= ~tcflag_t(ICANON)
    withUnsafeMutableBytes(of: &raw.c_cc) {
      $0[Int(VMIN)] = 0
      $0[Int(VTIME)] = 0
    }
    guard tcsetattr(device, TCSANOW, &raw) == 0 else { return -1 }
    defer { _ = tcsetattr(device, TCSANOW, &settings) }
    var buffer = [UInt8](repeating: 0, count: 256)
    var count = 0
    while true {
      let read = Darwin.read(device, &buffer, buffer.count)
      guard read > 0 else { return read == 0 ? count : -1 }
      count += read
    }
  }
}

/// A software key that opens what is sealed to its public half, as the Secure Enclave's key does in the gateway.
private struct SoftwareKey: CredentialOpeningKey {
  let key = P256.KeyAgreement.PrivateKey()
  var publicKey: P256.KeyAgreement.PublicKey { key.publicKey }
  func sharedSecretFromKeyAgreement(with publicKeyShare: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
    try key.sharedSecretFromKeyAgreement(with: publicKeyShare)
  }
}

/// `cerebryte-gateway credential set`, the built command, run on a terminal of the test's own, in a process group
/// of its own, with the caught signals at their defaults: signals sent to it, and the terminal's modes once it
/// exits, are what a shell would see. Its state directory holds a key file for a software key's public half, so
/// what it seals opens here.
private final class SetOnATerminal {
  let terminal: Terminal
  let directory: TemporaryDirectory
  let process: pid_t
  private let key = SoftwareKey()
  /// The terminal's modes before the command ran.
  let modesBefore: [UInt64]
  private var reaped: Int32?

  /// Starts the command, writing its standard error to `errors` when given, else to the terminal, and with the
  /// signals `ignoring` ignored, as `nohup` starts a command, through a shell that ignores them and runs it in its
  /// own place.
  init(errors: Int32? = nil, ignoring: [Int32] = []) throws {
    terminal = try Terminal()
    directory = try TemporaryDirectory()
    try CredentialKeyFile.write(
      blob: Data(repeating: 0x5A, count: 300), publicKey: key.publicKey,
      at: CredentialFiles.keyPath(in: directory.path))
    modesBefore = terminal.modes
    let path = try LaunchedExecutable.path(of: "cerebryte-gateway")
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, terminal.device, 0)
    posix_spawn_file_actions_adddup2(&actions, terminal.device, 1)
    posix_spawn_file_actions_adddup2(&actions, errors ?? terminal.device, 2)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(
      &attributes,
      Int16(
        POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attributes, 0)
    var defaults = sigset_t()
    sigemptyset(&defaults)
    for signal in [
      SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGPIPE, SIGUSR1, SIGUSR2, SIGALRM, SIGVTALRM, SIGPROF, SIGXCPU,
      SIGXFSZ, SIGTSTP, SIGTTIN, SIGTTOU,
    ] {
      sigaddset(&defaults, signal)
    }
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var mask = sigset_t()
    sigemptyset(&mask)
    posix_spawnattr_setsigmask(&attributes, &mask)
    let command = [path, "credential", "set", "--state-dir", directory.path]
    let shell = "/bin/sh"
    let traps = ignoring.map { "trap '' \($0); " }.joined()
    let words = ignoring.isEmpty ? command : [shell, "-c", traps + #"exec "$0" "$@""#] + command
    let arguments: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
    defer { arguments.forEach { free($0) } }
    var process: pid_t = 0
    let spawned = posix_spawn(
      &process, ignoring.isEmpty ? path : shell, &actions, &attributes, arguments, environ)
    guard spawned == 0 else { throw POSIXError(POSIXErrorCode(rawValue: spawned) ?? .EINVAL) }
    self.process = process
  }

  deinit {
    if reaped == nil {
      kill(process, SIGKILL)
      var status: Int32 = 0
      waitpid(process, &status, 0)
    }
  }

  /// The prompt, once shown.
  func prompt() -> String { terminal.shown(within: 10, until: "Credential: ") }

  /// The command's wait status once it exits, within 10 seconds; nil, and the command killed, if it has not.
  func exit() -> Int32? {
    if let reaped { return reaped }
    let end = Date().addingTimeInterval(10)
    var status: Int32 = 0
    while Date() < end {
      if waitpid(process, &status, WNOHANG) == process {
        reaped = status
        return status
      }
      usleep(10_000)
    }
    kill(process, SIGKILL)
    waitpid(process, &status, 0)
    reaped = -1
    return nil
  }

  /// Whether the command stops within 10 seconds.
  func stops() -> Bool {
    let end = Date().addingTimeInterval(10)
    var status: Int32 = 0
    while Date() < end {
      if waitpid(process, &status, WNOHANG | WUNTRACED) == process { return status & 0xFF == 0x7F }
      usleep(10_000)
    }
    return false
  }

  /// The value sealed, or nil for none.
  var sealed: String? {
    guard let contents = FileManager.default.contents(atPath: CredentialFiles.sealedPath(in: directory.path))
    else { return nil }
    return SealedCredential.open(contents, with: key)?.headerValue
  }
}

private func exitCode(_ status: Int32?) -> Int32? {
  guard let status, status & 0x7F == 0 else { return nil }
  return (status >> 8) & 0xFF
}

private func killingSignal(_ status: Int32?) -> Int32? {
  guard let status, status & 0x7F != 0, status & 0x7F != 0x7F else { return nil }
  return status & 0x7F
}

/// The tests that drive `credential set` on a terminal of their own, one at a time: run together, they ask for
/// so many terminals at once that opening one can fail.
@Suite(.timeLimit(.minutes(1)), .serialized) struct OnATerminal {
  /// On a terminal, `credential set` prompts, reads the line with echo off, seals it, and gives the terminal back as
  /// it was: the value typed is never shown.
  @Test(.timeLimit(.minutes(1))) func aCredentialTypedAtATerminalIsNotShown() throws {
    let command = try SetOnATerminal()
    let prompt = command.prompt()
    #expect(prompt.contains("Credential: "))
    #expect(!command.terminal.echoes)
    command.terminal.type("test-credential-not-real\n")
    #expect(exitCode(command.exit()) == 0)
    let after = command.terminal.shown(within: 0.3)
    #expect(!(prompt + after).contains("test-credential"), "\(prompt + after)")
    #expect(command.terminal.modes == command.modesBefore)
    #expect(command.sealed == "test-credential-not-real")
  }

  /// The terminal is set and given back at once, without waiting for what it shows to be read: a terminal stopped
  /// by its stop key, or one nobody reads, does not hold the command, with echo off, until it is.
  @Test(.timeLimit(.minutes(1))) func theTerminalIsGivenBackWithoutWaitingForItToBeRead() throws {
    let command = try SetOnATerminal()
    // The prompt is left unread on the terminal while the line is typed and read, once echo is off and what was
    // typed before is let go.
    let quiet = Date().addingTimeInterval(10)
    while command.terminal.echoes, Date() < quiet { usleep(5_000) }
    usleep(100_000)
    command.terminal.type("test-credential-not-real\n")
    #expect(exitCode(command.exit()) == 0, "the read waited for the terminal")
    #expect(command.terminal.modes == command.modesBefore)
    #expect(command.sealed == "test-credential-not-real")
  }

  /// The interrupt, quit, suspend and end-of-file keys end the read with nothing at once, mid-line, and the terminal
  /// is given back as it was.
  @Test(.timeLimit(.minutes(1)), arguments: [UInt8(0x03), 0x1C, 0x1A, 0x04])
  func aStoppingKeyEndsTheReadWithNothing(key: UInt8) throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    command.terminal.type(Array("test-cred".utf8) + [key])
    #expect(exitCode(command.exit()).map { $0 != 0 } == true)
    #expect(command.terminal.modes == command.modesBefore)
    #expect(!command.terminal.shown(within: 0.3).contains("test-cred"))
    #expect(command.sealed == nil)
  }

  /// The erase key takes back a character, every byte of it, and the kill key the whole line, as the terminal's own
  /// line handling would; a carriage return ends the line.
  @Test(.timeLimit(.minutes(1))) func theEraseAndKillKeysEditTheLine() throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    command.terminal.type(Array("wrong".utf8) + [0x15] + Array("test-credential-é".utf8) + [0x7F])
    command.terminal.type(Array("not-reax".utf8) + [0x7F, 0x08] + Array("al\r".utf8))
    #expect(exitCode(command.exit()) == 0)
    #expect(command.sealed == "test-credential-not-real")
  }

  /// A line that went past the most a credential may be is refused, even once erases bring it back within it, as
  /// what went past was never kept; the kill key starts the line again.
  @Test(.timeLimit(.minutes(1))) func aLineThatWentPastTheMostIsRefused() throws {
    let past = try SetOnATerminal()
    _ = past.prompt()
    past.terminal.type(String(repeating: "a", count: 4_000) + String(repeating: "b", count: 200))
    past.terminal.type(Array(repeating: 0x7F, count: 200) + [0x0A])
    #expect(exitCode(past.exit()).map { $0 != 0 } == true)
    #expect(past.sealed == nil)

    let again = try SetOnATerminal()
    _ = again.prompt()
    again.terminal.type(String(repeating: "a", count: 4_200))
    again.terminal.type([0x15] + Array("test-credential-not-real\n".utf8))
    #expect(exitCode(again.exit()) == 0)
    #expect(again.sealed == "test-credential-not-real")
  }

  /// A read that ends without a line, as when the terminal hangs up, seals nothing of what was typed.
  @Test(.timeLimit(.minutes(1))) func aLineCutShortIsNeverSealed() throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    command.terminal.type("test-cred")
    usleep(200_000)
    command.terminal.hangUp()
    #expect(command.exit() != nil)
    #expect(command.sealed == nil)
  }

  /// A signal from outside that ends the command mid-line ends it as it would have, by that signal, with nothing
  /// sealed and the terminal given back as it was.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      SIGTERM, SIGHUP, SIGQUIT, SIGINT, SIGUSR1, SIGUSR2, SIGALRM, SIGVTALRM, SIGPROF, SIGXCPU, SIGXFSZ,
    ])
  func aSignalThatEndsTheCommandGivesTheTerminalBack(signal: Int32) throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    command.terminal.type("test-cred")
    usleep(200_000)
    #expect(!command.terminal.echoes)
    kill(command.process, signal)
    #expect(killingSignal(command.exit()) == signal)
    #expect(command.terminal.modes == command.modesBefore)
    #expect(command.sealed == nil)
  }

  /// A prompt written where no one reads, a pipe whose reader is gone, ends the command by `SIGPIPE`, with the
  /// terminal given back as it was.
  @Test(.timeLimit(.minutes(1))) func aPromptNoOneReadsGivesTheTerminalBack() throws {
    var ends: [Int32] = [-1, -1]
    try #require(pipe(&ends) == 0)
    close(ends[0])
    let command = try SetOnATerminal(errors: ends[1])
    close(ends[1])
    #expect(killingSignal(command.exit()) == SIGPIPE)
    #expect(command.terminal.modes == command.modesBefore)
    #expect(command.sealed == nil)
  }

  /// A command stopped mid-line gives the terminal back while it is stopped, each time it is. Once continued it makes
  /// the terminal quiet again and prompts again, and the line goes on where it was: nothing typed is ever shown, and
  /// the line is sealed whole once it ends.
  @Test(.timeLimit(.minutes(1))) func aCommandStoppedMidLineGoesOnOnceContinued() throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    var shown = ""
    for part in ["test-cred", "-not"] {
      command.terminal.type(part)
      usleep(200_000)
      kill(command.process, SIGTSTP)
      #expect(command.stops())
      #expect(command.terminal.modes == command.modesBefore)
      kill(command.process, SIGCONT)
      let again = command.prompt()
      #expect(again.contains("Credential: "))
      #expect(!command.terminal.echoes)
      shown += again
    }
    command.terminal.type("-real\n")
    #expect(exitCode(command.exit()) == 0)
    shown += command.terminal.shown(within: 0.3)
    #expect(!shown.contains("-not") && !shown.contains("-real"), "\(shown)")
    #expect(command.terminal.modes == command.modesBefore)
    #expect(command.sealed == "test-cred-not-real")
  }

  /// A signal the command was started ignoring stays ignored, and the line goes on.
  @Test(.timeLimit(.minutes(1)), arguments: [SIGHUP, SIGUSR1, SIGALRM])
  func aSignalIgnoredAtTheStartStaysIgnored(signal: Int32) throws {
    let command = try SetOnATerminal(ignoring: [signal])
    _ = command.prompt()
    command.terminal.type("test-cred")
    usleep(200_000)
    kill(command.process, signal)
    usleep(200_000)
    #expect(!command.terminal.echoes)
    command.terminal.type("-not-real\n")
    #expect(exitCode(command.exit()) == 0)
    #expect(command.sealed == "test-cred-not-real")
  }

  /// What is typed after the line is let go as the terminal is given back, so none of it reaches what reads the
  /// terminal next, as a shell would, to run it.
  @Test(.timeLimit(.minutes(1))) func whatFollowsTheLineIsLetGo() throws {
    let command = try SetOnATerminal()
    _ = command.prompt()
    command.terminal.type("test-credential-not-real\nrm -rf important\n")
    #expect(exitCode(command.exit()) == 0)
    #expect(command.sealed == "test-credential-not-real")
    #expect(command.terminal.unread == 0)
  }
}

/// Input that is no terminal is read as it comes, with no prompt; a line longer than a credential is refused.
@Test(.timeLimit(.minutes(1))) func aLineFromAPipeIsReadWithNoPrompt() throws {
  for (line, expected) in [
    ("test-credential-not-real\nmore", "test-credential-not-real"),
    ("test-credential-not-real", "test-credential-not-real"),
    (String(repeating: "a", count: 4097) + "\n", nil), ("a b\n", nil), ("\n", nil),
  ] {
    var ends: [Int32] = [-1, -1]
    #expect(pipe(&ends) == 0)
    let output = Pipe()
    let bytes = Array(line.utf8)
    _ = bytes.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
    close(ends[1])
    let read = try SetCredential.readLine(
      from: ends[0], promptingOn: output.fileHandleForWriting.fileDescriptor)
    close(ends[0])
    try output.fileHandleForWriting.close()
    #expect(read?.headerValue == expected)
    #expect(try output.fileHandleForReading.readToEnd() == nil)
  }
}

/// A piped line that ends with a carriage return, as one written with CRLF does, is refused with an error that
/// names it; the carriage return is never taken off. One elsewhere in the line is refused as any byte that is not
/// printable is.
@Test(.timeLimit(.minutes(1))) func aPipedLineEndingInACarriageReturnIsRefusedByName() throws {
  let named =
    "no credential is set: the line ends with a carriage return; give one line of 1 to 4096 bytes of printable "
    + "ASCII, with no space, ended by a line feed alone."
  for line in ["test-credential-not-real\r\n", "test-credential-not-real\r", "\r\n"] {
    var ends: [Int32] = [-1, -1]
    #expect(pipe(&ends) == 0)
    let bytes = Array(line.utf8)
    _ = bytes.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
    close(ends[1])
    defer { close(ends[0]) }
    #expect("\(Array(line.utf8))") {
      try SetCredential.readLine(from: ends[0], promptingOn: STDERR_FILENO)
    } throws: { error in
      (error as? ValidationError)?.message == named
    }
  }
  var ends: [Int32] = [-1, -1]
  #expect(pipe(&ends) == 0)
  _ = Array("test-\rcredential\n".utf8).withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
  close(ends[1])
  defer { close(ends[0]) }
  #expect(try SetCredential.readLine(from: ends[0], promptingOn: STDERR_FILENO) == nil)
}

// MARK: - The scrape listener

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheGatewayHasNoScrapeListener() throws {
  let run = try Run.parse(stateDir)
  #expect(run.metricsListen == nil)
  #expect(run.scrapeSettings == ScrapeSettings())
  #expect(Run.helpMessage(columns: 400).contains("--metrics-listen"))
}

@Test(.timeLimit(.minutes(1))) func theGatewaysScrapeListenerTakesALoopbackAddress() throws {
  let run = try Run.parse(stateDir + ["--metrics-listen", "127.0.0.1:9466"])
  #expect(run.metricsListen == (try ScrapeAddress(parsing: "127.0.0.1:9466")))
  #expect(try Run.parse(stateDir + ["--metrics-listen", "[::1]:9466"]).metricsListen?.host == "::1")
}

/// The address is the listener's own check, parsed as the option is read: off loopback, or not in the form, the
/// command is refused before anything is opened.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["0.0.0.0:9466", "192.168.1.10:9466", "localhost:9466", "[::]:9466", "127.0.0.1", "127.0.0.1:0"])
func aGatewayScrapeAddressItCannotTakeIsRefused(address: String) throws {
  let refusal = try #require(throws: ScrapeAddress.Refusal.self) { try ScrapeAddress(parsing: address) }
  #expect {
    try Run.parse(stateDir + ["--metrics-listen", address])
  } throws: { error in
    Run.message(for: error)
      == "The value '\(address)' is invalid for '--metrics-listen <address:port>': \(refusal.reason)"
  }
}

/// The coordinator's own address is not the gateway's to listen on.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([] as [String], "127.0.0.1:23732"),
    (["--coordinator", "http://[::1]:24000"], "[::1]:24000"),
  ])
func aGatewayScrapeListenerOnTheCoordinatorsAddressIsRefused(options: [String], address: String) {
  #expect {
    try Run.parse(stateDir + options + ["--metrics-listen", address])
  } throws: { error in
    Run.message(for: error).hasPrefix(
      "--metrics-listen is \(address), the coordinator's own address and port")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ScrapeSettings.settings.map(\.name))
func aGatewayScrapeSettingIsTakenInItsRangeAndRefusedOutside(name: String) throws {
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

/// A cap on how long the listener's answers may wait that its largest answer would outlast refuses the run before
/// the state directory is written to: no database and no token are made.
@Test(.timeLimit(.minutes(1))) func aScrapeWaitCapTooShortRefusesTheRunAndMakesNothing() async throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let routesFile = directory.file("routes.json")
  try Data(#"{"routes":[\#(route("claude-opus"))]}"#.utf8).write(to: URL(fileURLWithPath: routesFile))
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let parsed = try Run.parse(
    [
      "--state-dir", directory.path, "--routes-file", routesFile, "--metrics-listen", "127.0.0.1:9466",
      "--metrics-scrape-write-min-bytes-per-second", "2048", "--metrics-scrape-write-wait-max-seconds", "30",
    ])
  await #expect(throws: WaitCapTooShort.self) { try await parsed.run(logger: CapturedLog().logger) }
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

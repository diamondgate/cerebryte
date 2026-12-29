import ArgumentParser
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebrytePreflight
import CerebryteProtocol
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

/// A setting outside its range is refused by its name and range, before anything is opened.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("--roster-refresh-seconds=29", "roster_refresh_seconds is 29; it must be from 30 to 3600"),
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
  ])
func aSettingOutOfRangeIsRefusedByName(argument: String, message: String) {
  #expect {
    try Run.parse(stateDir + [argument])
  } throws: { error in
    Run.message(for: error) == message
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

  init() throws {
    var controller: Int32 = -1
    var device: Int32 = -1
    guard openpty(&controller, &device, nil, nil, nil) == 0 else { throw POSIXError(.ENXIO) }
    (self.controller, self.device) = (controller, device)
  }

  deinit {
    close(controller)
    close(device)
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

  var echoes: Bool {
    var settings = termios()
    return tcgetattr(device, &settings) == 0 && settings.c_lflag & tcflag_t(ECHO) != 0
  }
}

/// `credential set`'s read of a line from a terminal, on a task of its own, whose result is waited for a while and
/// no longer: a read still waiting then is let go, by reading what the terminal shows and typing a line for it, so a
/// test of a read that waits fails rather than holding the run.
private final class TerminalRead: Sendable {
  /// The read's result once it ends: the line, or nil for none.
  private final class Result: Sendable {
    let value = Mutex<String??>(nil)
  }

  private let result = Result()
  private let task: Task<Void, Never>

  init(_ terminal: Terminal) {
    let device = terminal.device
    let result = result
    task = Task.detached {
      let value = SetCredential.readLine(from: device, promptingOn: device)?.headerValue
      result.value.withLock { $0 = .some(value) }
    }
  }

  /// The line read, nil for none, within 10 seconds; nil when the read was still waiting then.
  func value(_ terminal: Terminal) async throws -> String?? {
    let end = Date().addingTimeInterval(10)
    while result.value.withLock({ $0 }) == nil, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
    let value = result.value.withLock { $0 }
    while result.value.withLock({ $0 }) == nil {
      _ = terminal.shown(within: 0.1)
      terminal.type(Array("\n".utf8))
    }
    await task.value
    return value
  }
}

/// On a terminal, `credential set` prompts, reads the line with echo off, and gives the terminal back as it was: the
/// value typed is never shown.
@Test(.timeLimit(.minutes(1))) func aCredentialTypedAtATerminalIsNotShown() async throws {
  let terminal = try Terminal()
  #expect(terminal.echoes)
  let reading = TerminalRead(terminal)
  let prompt = terminal.shown(within: 10, until: "Credential: ")
  #expect(prompt.contains("Credential: "))
  #expect(!terminal.echoes)
  terminal.type(Array("test-credential-not-real\n".utf8))
  #expect(try await reading.value(terminal) == .some("test-credential-not-real"))
  let after = terminal.shown(within: 0.3)
  #expect(!(prompt + after).contains("test-credential"), "\(prompt + after)")
  #expect(terminal.echoes)
}

/// The terminal is set and given back at once, without waiting for what it shows to be read: a terminal stopped
/// by its stop key, or one nobody reads, does not hold the command, with echo off, until it is.
@Test(.timeLimit(.minutes(1))) func theTerminalIsGivenBackWithoutWaitingForItToBeRead() async throws {
  let terminal = try Terminal()
  let reading = TerminalRead(terminal)
  // The prompt is left unread on the terminal while the line is typed and read, once echo is off and what was
  // typed before is let go.
  let quiet = Date().addingTimeInterval(10)
  while terminal.echoes, Date() < quiet { try await Task.sleep(for: .milliseconds(5)) }
  try await Task.sleep(for: .milliseconds(100))
  terminal.type(Array("test-credential-not-real\n".utf8))
  #expect(try await reading.value(terminal) == .some("test-credential-not-real"), "the read waited")
  #expect(terminal.echoes)
}

/// The interrupt, quit, suspend and end-of-file keys end the read with nothing at once, mid-line, and the terminal
/// is given back as it was.
@Test(.timeLimit(.minutes(1)), arguments: [UInt8(0x03), 0x1C, 0x1A, 0x04])
func aStoppingKeyEndsTheReadWithNothing(key: UInt8) async throws {
  let terminal = try Terminal()
  let reading = TerminalRead(terminal)
  _ = terminal.shown(within: 10, until: "Credential: ")
  terminal.type(Array("test-cred".utf8) + [key])
  #expect(try await reading.value(terminal) == .some(nil))
  #expect(terminal.echoes)
  #expect(!terminal.shown(within: 0.3).contains("test-cred"))
}

/// The erase key takes back a byte and the kill key the whole line, as the terminal's own line handling would; a
/// carriage return ends the line.
@Test(.timeLimit(.minutes(1))) func theEraseAndKillKeysEditTheLine() async throws {
  let terminal = try Terminal()
  let reading = TerminalRead(terminal)
  _ = terminal.shown(within: 10, until: "Credential: ")
  terminal.type(Array("wrong".utf8) + [0x15] + Array("test-credential-not-reax".utf8) + [0x7F, 0x08])
  terminal.type(Array("al\r".utf8))
  #expect(try await reading.value(terminal) == .some("test-credential-not-real"))
  #expect(terminal.echoes)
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
    let read = SetCredential.readLine(from: ends[0], promptingOn: output.fileHandleForWriting.fileDescriptor)
    close(ends[0])
    try output.fileHandleForWriting.close()
    #expect(read?.headerValue == expected)
    #expect(try output.fileHandleForReading.readToEnd() == nil)
  }
}

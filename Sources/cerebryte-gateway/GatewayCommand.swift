import ArgumentParser
import CerebryteCommandLine
import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebryteGateway
import CerebrytePreflight
import CerebryteProtocol
import CerebryteScrape
import CerebryteSessionServer
import CerebryteStorage
import Dispatch
import Foundation
import Logging

@main
struct GatewayCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-gateway",
    abstract: "Run a Cerebryte model gateway, for development fleets only.",
    version: CerebryteVersion.current,
    subcommands: [Preflight.self, Enroll.self, Run.self, Credential.self]
  )

  static func main() async { await mainQuotingNothing() }
}

/// The state directory option every subcommand takes.
struct StateDirectoryOption: ParsableArguments {
  @Option(
    help: """
      Directory holding the gateway's node key (node-hardware-key, or node-key), its database (gateway.sqlite), \
      its fleet trust (fleet-trust.json) and its sealed credential (credential-key, credential.sealed). Must exist, be owned by this user with no group or other \
      permissions, and have no symbolic links in its path.
      """)
  var stateDir: String

  func validate() throws {
    // The working directory of a service is not something to rely on.
    guard stateDir.hasPrefix("/") else { throw ValidationError("--state-dir must be an absolute path.") }
  }
}

struct Enroll: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Hand an enrollment bundle to the gateway service and print the words to compare.",
    discussion: """
      `cerebryte-gateway run` on the same state directory, not yet enrolled, takes the bundle up, creates the \
      node key itself and sends the request. Once the coordinator holds it, this prints 12 words: check that the \
      authority shows the same first six, then type the last six there to approve. The gateway logs \
      enrollment_completed once it adopts the answer, or enrollment_failed, as it does when the roster does not \
      let it serve (docs/spec/gateway.md, "The gateway node"). The bundle holds a single-use token: pass - to \
      read it from standard input, since a value on the command line is visible to other users' process \
      listings. \(PreflightHelp.enroll)
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "The enrollment bundle, or - to read it from standard input.")
  var bundle: String

  @Option(name: .customLong("node-id"), help: "The node id the bundle's token grants.")
  var nodeID: String

  @Flag(
    help: """
      Hold the node key in software rather than in this Mac's Secure Enclave. The roster records it, and \
      approval stays below the ceiling.
      """)
  var softwareKey = false

  @Flag(
    help: """
      Report that the words are compared at this device's own console. Without it the request reports a remote \
      confirmation, and approval stays below the ceiling.
      """)
  var confirmedAtConsole = false

  @Option(help: "How long to wait for the gateway service to send the request.")
  var waitSeconds: Int64 = 120

  @OptionGroup var server: TimeServerOption

  @Flag(help: ArgumentHelp(PreflightHelp.acceptClockRisk))
  var acceptClockRisk = false

  func validate() throws {
    guard Token.isValid(nodeID) else { throw ValidationError("--node-id must be a roster name.") }
    // The coordinator's own audience: a hello to a gateway of that id could never reach it, so none enrolls as one.
    guard nodeID != GatewayStanding.coordinatorID else {
      throw ValidationError(
        "--node-id cannot be \(GatewayStanding.coordinatorID): it is the coordinator's own id.")
    }
    guard waitSeconds > 0 else { throw ValidationError("--wait-seconds must be positive.") }
  }

  func run() async throws {
    try await run(
      preflight: .machine, logger: Logger(label: "cerebryte-gateway"),
      standardError: { FileHandle.standardError.write(Data($0.utf8)) })
  }

  /// The enrollment, once preflight on `system` has passed, or failed only as `--accept-clock-risk` accepts.
  func run(preflight system: PreflightSystem, logger: Logger, standardError: (String) -> Void) async throws {
    try await NodePreflight.beforeEnrolling(
      "cerebryte-gateway", on: system, timeServer: server.timeServer, acceptingClockRisk: acceptClockRisk,
      logger: logger, write: standardError)
    let line = (bundle == "-" ? readLine(strippingNewline: true) ?? "" : bundle)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      _ = try EnrollmentBundle(parsing: line)
    } catch {
      throw ValidationError("the bundle is refused: \(error.rawValue)")
    }
    let files = EnrollmentFiles(stateDirectory: state.stateDir)
    try files.handOff(
      EnrollmentHandoff(
        bundle: line, nodeID: nodeID, keyStorage: softwareKey ? .software : .hardware,
        confirmedAtConsole: confirmedAtConsole))
    switch await files.awaitRequest(
      within: .seconds(waitSeconds), polling: .milliseconds(250), clock: ContinuousClock())
    {
    case .sent(let requestID, let fingerprint):
      print(
        """
        Request \(requestID.uuidString.lowercased()) is waiting for approval. Compare these words with the \
        authority's:

          \(fingerprint.groups.map { $0.joined(separator: " ") }.joined(separator: "   "))

        If the first six match, type the last six at the authority to approve.
        """)
    case .ended: throw EnrollError.ended
    case .notTakenUp: throw EnrollError.notTakenUp
    case .notSent: throw EnrollError.notSent
    }
  }
}

enum EnrollError: Error, CustomStringConvertible {
  case ended
  case notTakenUp
  case notSent

  var description: String {
    switch self {
    case .ended:
      """
      the gateway ended the enrollment: see enrollment_failed in its log, whose reason says why, such as a roster \
      that does not let it serve
      """
    case .notTakenUp:
      """
      no gateway took the bundle up: start `cerebryte-gateway run` on this state directory; it takes the bundle \
      up when it starts
      """
    case .notSent:
      """
      the gateway made the request, but the coordinator has not taken it yet: see the gateway's log; it keeps \
      trying until the token closes
      """
    }
  }
}

struct Credential: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Set or remove the credential the gateway sends to the model provider.",
    discussion: """
      The credential is sealed in the state directory to a key the gateway keeps in this Mac's Secure Enclave, \
      which `cerebryte-gateway run` makes as it starts the first time (docs/spec/gateway.md, "Credential"). The \
      gateway reads it as it starts, and once more when the provider refuses it.
      """,
    subcommands: [SetCredential.self, RemoveCredential.self])
}

struct SetCredential: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "set",
    abstract: "Read the credential from standard input and seal it in place of any there.",
    discussion: """
      Reads one line from standard input; on a terminal it prompts for it and the line is not echoed: the erase \
      and kill keys edit it, and the interrupt key ends it with nothing set. A stop gives the terminal back, and \
      the line goes on once the command is in the foreground again. A credential is never an argument, \
      since other users' process listings show those. It is 1 to 4096 bytes of printable ASCII, with no space. \
      The gateway must have made its key first: start `cerebryte-gateway run` on the state directory once. Start \
      the gateway again for the credential to take effect.
      """)

  @OptionGroup var state: StateDirectoryOption

  func run() throws {
    try run(reading: { () throws(ValidationError) in
      try Self.readLine(from: STDIN_FILENO, promptingOn: STDERR_FILENO)
    })
  }

  /// Turns core dumps off, so no dump of this process holds the value, and checks the key the value is sealed to,
  /// before the value is read.
  /// - Parameter hardening: done first: ``GatewayStartup/disableCoreDumps(setting:)`` but in tests.
  func run(
    hardening: () throws(GatewayStartupError) -> Void = { () throws(GatewayStartupError) in
      try GatewayStartup.disableCoreDumps()
    },
    reading: () throws(ValidationError) -> ModelCredential?
  ) throws {
    try hardening()
    _ = try CredentialFiles.recipient(in: state.stateDir)
    guard let credential = try reading() else {
      throw ValidationError(
        "no credential is set: give one line of 1 to 4096 bytes of printable ASCII, with no space.")
    }
    defer { credential.clear() }
    try CredentialFiles.write(credential, in: state.stateDir)
  }

  /// One line from `input`, read into a buffer cleared before it is let go: nil for a line that is not a
  /// credential, or none. A line that grew longer than a credential may be is refused at its end, even when
  /// erases brought it back within the most, as what went past was never kept; the kill key starts it again. When
  /// `input` is a terminal, `prompt` is written to `output` and the line is read a byte at a time with the terminal
  /// held quiet (``QuietTerminal``): echo and the terminal's own line handling are off, the erase key takes back a
  /// character, back to its first byte, and the kill key the line, and the interrupt, quit, suspend and end-of-file
  /// keys are read as bytes that end the read with nothing. On a terminal, a read that gives anything but one byte,
  /// at its end, on an error, or interrupted, ends the read with nothing too, so a line cut short is never sealed:
  /// but for one a signal stopped the command during, read again once it is back in the foreground. Input that is
  /// no terminal is read to its first line feed or its end, so a last line with no line feed is taken as it is; a
  /// line that ends with a carriage return throws, saying so.
  static func readLine(from input: Int32, promptingOn output: Int32, prompt: String = "Credential: ")
    throws(ValidationError) -> ModelCredential?
  {
    var buffer = [UInt8](repeating: 0, count: ModelCredential.maximumCount)
    var byte: UInt8 = 0
    defer {
      byte = 0
      buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    }
    var saved = termios()
    let isTerminal = isatty(input) == 1 && tcgetattr(input, &saved) == 0
    var keys = TerminalKeys()
    var quiet: QuietTerminal?
    if isTerminal {
      quiet = QuietTerminal(input, saved: saved, prompt: Array(prompt.utf8), on: output)
      guard quiet != nil else { return nil }
      keys = TerminalKeys(saved)
    }
    defer { quiet = nil }
    var count = 0
    var overflowed = false
    while true {
      let stops = quiet?.stops ?? 0
      let read = Darwin.read(input, &byte, 1)
      if isTerminal {
        if read < 0, quiet?.readsAgain(afterFailingWith: errno, stopsBefore: stops) == true {
          continue
        }
        guard read == 1 else { return nil }
      } else {
        if read < 0, errno == EINTR { continue }
        guard read >= 0 else { return nil }
        if read == 0 { break }
      }
      if byte == UInt8(ascii: "\n") || (isTerminal && byte == UInt8(ascii: "\r")) { break }
      if keys.ending.contains(byte) { return nil }
      if keys.erase.contains(byte) {
        // Back to the first byte of the character, so no part of one is left.
        while count > 0 {
          count -= 1
          let erased = buffer[count]
          buffer[count] = 0
          if erased & 0xC0 != 0x80 { break }
        }
      } else if keys.kill == byte {
        buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
        count = 0
        overflowed = false
      } else if count < buffer.count {
        buffer[count] = byte
        count += 1
      } else {
        overflowed = true
      }
    }
    guard !overflowed else { return nil }
    // A line from a file written with CRLF ends with a carriage return, which is no part of a credential: it is
    // refused by name, never taken off.
    guard count == 0 || buffer[count - 1] != UInt8(ascii: "\r") else {
      throw ValidationError(
        "no credential is set: the line ends with a carriage return; give one line of 1 to 4096 bytes of "
          + "printable ASCII, with no space, ended by a line feed alone.")
    }
    return buffer.withUnsafeBytes { ModelCredential(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
  }
}

/// The keys a terminal's settings name for editing a line and for stopping, which
/// ``SetCredential/readLine(from:promptingOn:prompt:)`` handles itself while the terminal's own handling is off.
/// None for input that is no terminal.
private struct TerminalKeys {
  var erase: Set<UInt8> = []
  var kill: UInt8?
  var ending: Set<UInt8> = []

  init() {}

  /// The value of a key that is off: `_POSIX_VDISABLE` in `<sys/unistd.h>`, a macro Swift does not import.
  private static let disabled: UInt8 = 0xFF

  init(_ settings: termios) {
    func key(_ index: Int32) -> UInt8? {
      let value = withUnsafeBytes(of: settings.c_cc) { $0[Int(index)] }
      return value == Self.disabled ? nil : value
    }
    erase = Set([key(VERASE), 0x7F, 0x08].compactMap { $0 })
    kill = key(VKILL)
    ending = Set([key(VINTR), key(VQUIT), key(VSUSP), key(VEOF)].compactMap { $0 })
  }
}

struct RemoveCredential: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "remove",
    abstract: "Remove the sealed credential and the key that opens it.",
    discussion: """
      The gateway refuses to start without a credential once it is removed, and makes a new key as it does.
      """)

  @OptionGroup var state: StateDirectoryOption

  func run() throws {
    try CredentialFiles.remove(in: state.stateDir)
  }
}

/// The time server option `preflight` and `enroll` take, refused when it is not a host name or an address.
struct TimeServerOption: ParsableArguments {
  @Option(name: .customLong("time-server"), help: ArgumentHelp(PreflightHelp.timeServer, valueName: "host"))
  var host: String?

  var timeServer: TimeServer? { host.flatMap(TimeServer.init) }

  func validate() throws {
    // Refused here rather than as the value is parsed, so the reason is shown: it quotes nothing given.
    if let host, TimeServer(host) == nil { throw ValidationError(PreflightHelp.timeServerRefused) }
  }
}

struct Preflight: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: PreflightHelp.abstract, discussion: PreflightHelp.discussion)

  @OptionGroup var server: TimeServerOption

  @Flag(help: ArgumentHelp(PreflightHelp.json))
  var json = false

  func run() async throws { try await run(on: .machine, print: { Swift.print($0, terminator: "") }) }

  /// Prints the report of preflight on `system`, and exits 1 when a check failed.
  func run(on system: PreflightSystem, print: (String) -> Void) async throws {
    let report = await NodePreflight.run(on: system, timeServer: server.timeServer)
    print(json ? try report.json() + "\n" : report.text)
    guard report.exitCode == 0 else { throw ExitCode(report.exitCode) }
  }
}

struct Run: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Answer routed sessions with the routes given until stopped with SIGINT or SIGTERM.",
    discussion: """
      For development fleets only: a trust file, or a roster held, that is not a development fleet's refuses the \
      start. A state directory that is not enrolled waits for `enroll` to hand it a bundle, then enrolls before \
      it runs. Each setting and scrape setting below is refused outside its range, and one set to other than its \
      default is logged as gateway_setting_changed at start (docs/operations.md, "Gateway settings"). Once it \
      serves, the gateway dials its link to the coordinator, which carries its routed sessions, and dials it \
      again whenever it ends (docs/spec/link.md).
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(
    help: """
      The coordinator's address, which the gateway reads its roster from and dials its link to: plain HTTP to an \
      IP address and port, such as http://192.0.2.10:23732 or http://[2001:db8::10]:23732. Names, localhost \
      among them, are refused.
      """)
  var coordinator = CoordinatorAddress.standard

  @Option(
    help: """
      The routes file: strict JSON {"routes": [...]}, each route with its name, dialect, model, max_tokens, \
      prices, versions and betas, read once at start (docs/spec/gateway.md, "Routes"). An absolute path.
      """)
  var routesFile: String

  @Option(help: "Seconds a pending session waits for its finish.")
  var sessionPendingSeconds = SessionSettings().pendingSeconds

  @Option(help: "Seconds a session stays open with no frame either way; at most the default.")
  var sessionIdleSeconds = SessionSettings().idleSeconds

  @Option(help: "Seconds a session stays open at most; at most the default.")
  var sessionMaxAgeSeconds = SessionSettings().maximumAgeSeconds

  @Option(
    help: """
      Sessions one identity holds at most; at the limit its longest-idle one with no request being answered, or \
      its longest-idle one when each has one, is ended. From 2 to 16.
      """)
  var sessionsPerIdentity = SessionSettings().perIdentity

  @Option(help: "Sessions held at most, pending ones included.")
  var sessionsTotal = SessionSettings().total

  @Option(help: "Pending sessions held at most.")
  var sessionsPending = SessionSettings().pending

  @Option(
    help: "Raise session_handshake_refusals once more handshakes than this are refused within the window.")
  var sessionRefusalAlertThreshold = SessionSettings().refusalAlertThreshold

  @Option(
    help: """
      The window of session_refusal_alert_threshold, and the least time between two session_suite_below_floor \
      alerts or two session_refused lines of one kind, in seconds.
      """)
  var sessionRefusalAlertWindowSeconds = SessionSettings().refusalAlertWindowSeconds

  @Option(
    help: """
      Requests one identity has answered a minute at most, inside a session; past it, each is refused \
      rate_limited. From 60 to 6000.
      """)
  var rateLimitRequestsPerMinute = RateLimitSettings().requestsPerMinute

  @Option(
    help:
      "Hellos one identity has taken a minute at most; past it, each is refused rate_limited. From 2 to 120.")
  var rateLimitHandshakesPerMinute = RateLimitSettings().handshakesPerMinute

  @Option(
    help: """
      Checks of hellos' signatures run at once at most; past it, each is refused verification_busy. Twice the \
      active cores by default. From 1 to 256.
      """)
  var verificationsMax = RateLimitSettings().verificationsMaximum

  @OptionGroup var clockGuard: ClockGuardOptions

  @Option(
    help:
      "Seconds between reads of the directory in the gateway's session with the coordinator. From 30 to 3600."
  )
  var rosterRefreshSeconds = GatewaySettings().rosterRefreshSeconds

  @Option(
    help: """
      Exchanges in flight on the gateway's link to the coordinator at most; past it a hello or frame is answered \
      at once with 503 responder_unavailable and nothing done. Best set at least as high as the coordinator's \
      setting of the same name. From 8 to 1024.
      """)
  var linkExchangesInFlight = GatewaySettings().linkExchangesInFlight

  @Option(
    help: """
      Seconds the shortest wait before the gateway dials its link to the coordinator again is; each wait is \
      drawn at random from this up to a bound that starts here and doubles with each failed dial in turn, up to \
      --link-retry-max-seconds. From 1 to 30.
      """)
  var linkRetryInitialSeconds = GatewaySettings().linkRetryInitialSeconds

  @Option(
    help: """
      Seconds a wait before the gateway dials its link again may be at most; a dial refused for what something \
      else has to change first waits from half this to this. From 10, and at least \
      --link-retry-initial-seconds, to 600.
      """)
  var linkRetryMaxSeconds = GatewaySettings().linkRetryMaxSeconds

  @Option(
    help: """
      Seconds the gateway's link to the coordinator may be down before model_link_down is raised, once each time \
      it is down. From 60 to 3600.
      """)
  var linkDownAlertSeconds = GatewaySettings().linkDownAlertSeconds

  @Option(
    help: """
      Seconds a wait before the gateway dials its link again may be at most after the coordinator refused its \
      sign-in for what only a change to the gateway or its configuration mends, such as the wrong fleet; each \
      wait is drawn at random from --link-retry-initial-seconds up to this. From 300 to 3600.
      """)
  var linkRetryStoppedSeconds = GatewaySettings().linkRetryStoppedSeconds

  @Option(
    help: """
      Bytes of a provider's reply the gateway holds for a model request at most; past them it cuts the reply. \
      From 1048576 (1 MiB) to 134217728 (128 MiB).
      """)
  var modelReplyMaxBytes = GatewaySettings().modelReplyMaxBytes

  @Option(
    help: """
      Model requests of one identity running, or ended with their end not yet read, at once, at most; past it a \
      start is refused over_capacity. From 1 to 16.
      """)
  var modelStreamsPerIdentity = GatewaySettings().modelStreamsPerIdentity

  @Option(
    help: """
      Model requests running, or ended with their end not yet read, at once, at most, of every identity; past it \
      a start is refused over_capacity. From 1 to 64.
      """)
  var modelStreamsTotal = GatewaySettings().modelStreamsTotal

  @Option(
    help: """
      Bytes of the replies read to their end the gateway keeps for a read again, at most, of every identity; past \
      them it lets go of the oldest of the identity that keeps the most. From model_reply_max_bytes to 1073741824 \
      (1 GiB).
      """)
  var modelRetainedBytes = GatewaySettings().modelRetainedBytes

  @Option(help: "Seconds a reply is held once it ended, read or not. From 120 to 3600.")
  var modelReplyRetentionSeconds = GatewaySettings().modelReplyRetentionSeconds

  @Option(
    help: """
      Seconds a running model request no read began for is held; then it is abandoned. From 30 to 600.
      """)
  var modelReplyAbandonSeconds = GatewaySettings().modelReplyAbandonSeconds

  @Option(
    help: """
      Seconds an ended model request's row is kept. From 360 plus clock_backwards_limit_seconds to 34560000 (400 \
      days).
      """)
  var modelRequestRetentionSeconds = GatewaySettings().modelRequestRetentionSeconds

  @Option(
    help: """
      Seconds a request to the model provider may take at most, from when it is sent to its reply's last byte; \
      past them the request ends. From 60 to 3600.
      """)
  var modelRequestMaxSeconds = GatewaySettings().modelRequestMaxSeconds

  @Option(
    help: """
      Seconds a request to the model provider may wait at most for its reply's head, and then between the \
      reply's bytes; past them the request ends. From 30 to 600.
      """)
  var modelRequestIdleSeconds = GatewaySettings().modelRequestIdleSeconds

  @Option(
    help: """
      Model requests one identity may start a minute at most; past it a start is refused rate_limited. From 1 to \
      600.
      """)
  var modelStartsPerMinute = GatewaySettings().modelStartsPerMinute

  @Option(
    help: """
      Usage reads one identity may make a minute at most; past it a read is refused rate_limited. From 1 to 120.
      """)
  var modelUsageReadsPerMinute = GatewaySettings().modelUsageReadsPerMinute

  @Option(
    name: .customLong("model-budget-device-daily-usd"),
    help: """
      What one identity's model requests may be charged in a UTC day, in whole USD; past it a start is refused \
      quota_exceeded. From 1 to 100000, or unlimited.
      """)
  var modelBudgetDeviceDailyUSD = BudgetOption(GatewaySettings().modelBudgetDeviceDailyUSD)

  @Option(
    name: .customLong("model-budget-device-monthly-usd"),
    help: """
      What one identity's model requests may be charged in a UTC month, in whole USD. From 1 to 1000000, or \
      unlimited.
      """)
  var modelBudgetDeviceMonthlyUSD = BudgetOption(GatewaySettings().modelBudgetDeviceMonthlyUSD)

  @Option(
    name: .customLong("model-budget-fleet-monthly-usd"),
    help: """
      What every model request of this gateway may be charged in a UTC month, in whole USD. From 1 to 10000000, \
      or unlimited.
      """)
  var modelBudgetFleetMonthlyUSD = BudgetOption(GatewaySettings().modelBudgetFleetMonthlyUSD)

  @Option(help: "Months the usage journal keeps a model request, the current one counted. From 2 to 120.")
  var modelUsageRetentionMonths = GatewaySettings().modelUsageRetentionMonths

  @Option(
    help: """
      Percent of the gateway's monthly budget its month may count before model_fleet_budget_threshold is \
      raised, once a month. From 1 to 100.
      """)
  var modelFleetBudgetAlertPercent = GatewaySettings().modelFleetBudgetAlertPercent

  /// The scrape listener's address, parsed as the option is read: one it cannot take refuses the command.
  @Option(
    help: ArgumentHelp(
      """
      Serve the gateway's metrics to a local scraper on this address and port, a loopback address only, as \
      127.0.0.1:9466 or [::1]:9466. The scraper presents the token in metrics-scrape-token in the state \
      directory, made on the first start with it. It answers whether or not the coordinator does. Off unless \
      given.
      """, valueName: "address:port"),
    transform: Self.scrapeAddress)
  var metricsListen: ScrapeAddress?

  @Option(help: "Seconds one rendering of the metrics answers every scrape for.")
  var metricsScrapeCacheSeconds = ScrapeSettings().cacheSeconds

  @Option(help: "Log metrics_scrape_refused at most once within this long for each reason.")
  var metricsScrapeRefusalLogWindowSeconds = ScrapeSettings().refusalLogWindowSeconds

  @Option(
    help: "Connections the scrape listener holds open at most; past it, new ones wait until one closes.")
  var metricsScrapeConnectionsMax = ScrapeSettings().connectionsMaximum

  @Option(
    help: """
      The allowance, in seconds, of the scrape listener's rate on answers: from when bytes of a connection's \
      answers begin to wait to be sent, the time --metrics-scrape-write-min-bytes-per-second does not hold them to.
      """)
  var metricsScrapeWriteStallSeconds = ScrapeSettings().writeStallSeconds

  @Option(
    help: """
      Bytes a second the scrape listener holds a connection's waiting answers to, on average from when they began \
      to wait, past the allowance; a connection that falls short is closed.
      """)
  var metricsScrapeWriteMinBytesPerSecond = ScrapeSettings().writeMinBytesPerSecond

  @Option(
    help: """
      Seconds the scrape listener lets bytes of a connection's answers wait to be sent without a break; past them \
      it closes the connection. With --metrics-listen, run refuses to start when a 4 MiB answer at \
      --metrics-scrape-write-min-bytes-per-second, plus --metrics-scrape-write-stall-seconds, would take longer.
      """)
  var metricsScrapeWriteWaitMaxSeconds = ScrapeSettings().writeWaitMaxSeconds

  private static func scrapeAddress(_ text: String) throws -> ScrapeAddress {
    do {
      return try ScrapeAddress(parsing: text)
    } catch {
      throw ValidationError(error.reason)
    }
  }

  /// The scrape settings as given.
  var scrapeSettings: ScrapeSettings {
    var settings = ScrapeSettings()
    settings.cacheSeconds = metricsScrapeCacheSeconds
    settings.refusalLogWindowSeconds = metricsScrapeRefusalLogWindowSeconds
    settings.connectionsMaximum = metricsScrapeConnectionsMax
    settings.writeStallSeconds = metricsScrapeWriteStallSeconds
    settings.writeMinBytesPerSecond = metricsScrapeWriteMinBytesPerSecond
    settings.writeWaitMaxSeconds = metricsScrapeWriteWaitMaxSeconds
    return settings
  }

  /// The settings as given.
  var settings: GatewaySettings {
    var settings = GatewaySettings()
    settings.sessions.pendingSeconds = sessionPendingSeconds
    settings.sessions.idleSeconds = sessionIdleSeconds
    settings.sessions.maximumAgeSeconds = sessionMaxAgeSeconds
    settings.sessions.perIdentity = sessionsPerIdentity
    settings.sessions.total = sessionsTotal
    settings.sessions.pending = sessionsPending
    settings.sessions.refusalAlertThreshold = sessionRefusalAlertThreshold
    settings.sessions.refusalAlertWindowSeconds = sessionRefusalAlertWindowSeconds
    settings.rateLimits.requestsPerMinute = rateLimitRequestsPerMinute
    settings.rateLimits.handshakesPerMinute = rateLimitHandshakesPerMinute
    settings.rateLimits.verificationsMaximum = verificationsMax
    settings.clock = clockGuard.settings
    settings.rosterRefreshSeconds = rosterRefreshSeconds
    settings.linkExchangesInFlight = linkExchangesInFlight
    settings.linkRetryInitialSeconds = linkRetryInitialSeconds
    settings.linkRetryMaxSeconds = linkRetryMaxSeconds
    settings.linkDownAlertSeconds = linkDownAlertSeconds
    settings.linkRetryStoppedSeconds = linkRetryStoppedSeconds
    settings.modelReplyMaxBytes = modelReplyMaxBytes
    settings.modelStreamsPerIdentity = modelStreamsPerIdentity
    settings.modelStreamsTotal = modelStreamsTotal
    settings.modelRetainedBytes = modelRetainedBytes
    settings.modelReplyRetentionSeconds = modelReplyRetentionSeconds
    settings.modelReplyAbandonSeconds = modelReplyAbandonSeconds
    settings.modelRequestRetentionSeconds = modelRequestRetentionSeconds
    settings.modelRequestMaxSeconds = modelRequestMaxSeconds
    settings.modelRequestIdleSeconds = modelRequestIdleSeconds
    settings.modelStartsPerMinute = modelStartsPerMinute
    settings.modelUsageReadsPerMinute = modelUsageReadsPerMinute
    settings.modelBudgetDeviceDailyUSD = modelBudgetDeviceDailyUSD.usd
    settings.modelBudgetDeviceMonthlyUSD = modelBudgetDeviceMonthlyUSD.usd
    settings.modelBudgetFleetMonthlyUSD = modelBudgetFleetMonthlyUSD.usd
    settings.modelUsageRetentionMonths = modelUsageRetentionMonths
    settings.modelFleetBudgetAlertPercent = modelFleetBudgetAlertPercent
    return settings
  }

  var coordinatorAddress: CoordinatorAddress {
    get throws { try CoordinatorAddress(coordinator) }
  }

  /// The machine's clocks, the guard on them made with the clock settings as given, its advancing mark written as a
  /// worker's is, every 15 s, by the first sweep due. A clock offset is refused here, before anything is opened, unless
  /// the state directory trusts a development fleet.
  var clocks: NodeClocks {
    get throws {
      #if DEBUG
        do {
          return try .machine(
            settings: clockGuard.settings, markWriteInterval: ClockGuard.workerMarkWriteInterval,
            systemClockOffsetSeconds: clockGuard.systemClockOffsetSeconds, inStateDirectory: state.stateDir)
        } catch {
          throw ValidationError(error.description)
        }
      #else
        .machine(settings: clockGuard.settings, markWriteInterval: ClockGuard.workerMarkWriteInterval)
      #endif
    }
  }

  func validate() throws {
    guard routesFile.hasPrefix("/") else { throw ValidationError("--routes-file must be an absolute path.") }
    let coordinator: CoordinatorAddress
    do {
      coordinator = try coordinatorAddress
      try settings.validate()
      try scrapeSettings.validate()
    } catch {
      throw ValidationError("\(error)")
    }
    if let metricsListen, Self.collides(metricsListen, with: coordinator) {
      throw ValidationError(
        """
        --metrics-listen is \(metricsListen), the coordinator's own address and port (--coordinator \
        \(coordinator.url.absoluteString)); give the scrape listener a port of its own
        """)
    }
  }

  /// Whether the listener would take the coordinator's socket on this host: while the coordinator is down, the
  /// gateway's own requests would reach it, and the coordinator could not bind when it came back.
  private static func collides(_ address: ScrapeAddress, with coordinator: CoordinatorAddress) -> Bool {
    let components = URLComponents(url: coordinator.url, resolvingAgainstBaseURL: false)
    let host = (components?.percentEncodedHost ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    return address.collides(withHost: host, port: components?.port ?? 80)
  }

  func run() async throws {
    let logger = Logger(label: "cerebryte-gateway")
    let running = Task { try await run(logger: logger) }
    // Stopping ends every session and writes the clock's mark; nothing else of a session is kept.
    let signals = [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        logger.info("gateway_stopping", metadata: ["signal": "\(number)"])
        running.cancel()
      }
      source.activate()
      return source
    }
    defer { signals.forEach { $0.cancel() } }
    try await running.value
  }

  /// The gateway, until the task is canceled. A refused start is logged as `gateway_start_refused` with its reason.
  func run(logger: Logger) async throws {
    // A refused clock offset stops the start before the state directory is written to.
    let clocks = try clocks
    #if DEBUG
      clockGuard.warnOfSystemClockOffset(logger: logger)
    #endif
    let routes: ModelRoutes
    do {
      routes = try ModelRoutes.load(from: routesFile)
    } catch {
      logger.error(
        "gateway_start_refused", metadata: ["reason": "routes_refused", "detail": "\(error.reason)"])
      throw RoutesFileRefused(reason: error.reason)
    }
    let coordinator = try coordinatorAddress
    // Before anything in the state directory is made or opened, so a refused start changes none of it.
    if metricsListen != nil {
      try scrapeSettings.checkWaitCap()
      try GatewayServer.checkDescriptors(scrape: scrapeSettings, in: DescriptorBudget.current())
    }
    let scrape = metricsListen.map { GatewayServer.Scrape(address: $0, settings: scrapeSettings) }
    do throws(GatewayStartupError) {
      try await GatewayServer.run(
        stateDirectory: state.stateDir, coordinator: coordinator, routes: routes, settings: settings,
        clocks: clocks, scrape: scrape, logger: logger)
    } catch .stopped {
      return
    } catch {
      logger.error("gateway_start_refused", metadata: ["reason": "\(error.reason)"])
      throw error
    }
  }
}

/// A routes file the gateway cannot take: the start stops before the state directory is opened.
struct RoutesFileRefused: Error, Equatable, CustomStringConvertible {
  let reason: String

  var description: String { "--routes-file is refused: \(reason); see docs/spec/gateway.md, \"Routes\"" }
}

/// The clock guard's settings (docs/spec/time.md), each refused outside its range.
struct ClockGuardOptions: ParsableArguments {
  @Option(
    help: """
      Seconds the system clock may be behind the latest time this node has trusted before new work is refused; \
      a forward step this large or larger waits to settle. From 1 to 60.
      """)
  var clockBackwardsLimitSeconds = ClockGuardSettings.defaults.backwardsLimitSeconds

  @Option(help: "Seconds a forward step must hold before its time is adopted. From 30 to 3600.")
  var clockStepSettleSeconds = ClockGuardSettings.defaults.stepSettleSeconds

  @Option(
    help: """
      Parts per million of elapsed time by which the clock may gain without counting toward a step. From 100 \
      to 1000.
      """)
  var clockDriftDrainPpm = ClockGuardSettings.defaults.driftDrainPPM

  @Option(
    help: """
      Milliseconds the monotonic clock may move across a read of the system clock before the read is taken \
      again. From 1 to 250.
      """)
  var clockReadSpreadMilliseconds = ClockGuardSettings.defaults.readSpreadMilliseconds

  #if DEBUG
    /// **Development only**, hidden, and in debug builds alone: the system clock read this many seconds ahead of the
    /// machine's, or behind it, to inject a clock fault without changing the machine's clock.
    @Option(
      name: .customLong("clock-offset-seconds"), parsing: .unconditional,
      help: ArgumentHelp(
        """
        Development only: read the system clock this many seconds ahead, or behind when negative, up to 10 years \
        either way. Refused unless the node trusts a development fleet.
        """, visibility: .hidden))
    var systemClockOffsetSeconds: Int64 = 0
  #endif

  /// The settings as given.
  var settings: ClockGuardSettings {
    var settings = ClockGuardSettings()
    settings.backwardsLimitSeconds = clockBackwardsLimitSeconds
    settings.stepSettleSeconds = clockStepSettleSeconds
    settings.driftDrainPPM = clockDriftDrainPpm
    settings.readSpreadMilliseconds = clockReadSpreadMilliseconds
    return settings
  }

  func validate() throws {
    #if DEBUG
      let range = NodeClocks.systemClockOffsetRange
      guard range.contains(systemClockOffsetSeconds) else {
        throw ValidationError(
          "clock_offset_seconds is \(systemClockOffsetSeconds); it must be from \(range.lowerBound) to \(range.upperBound)"
        )
      }
    #endif
  }

  #if DEBUG
    /// Warns of an offset other than 0, as of every setting not at its default.
    func warnOfSystemClockOffset(logger: Logger) {
      guard systemClockOffsetSeconds != 0 else { return }
      logger.warning(
        "gateway_setting_changed",
        metadata: ["setting": "clock_offset_seconds", "value": "\(systemClockOffsetSeconds)", "default": "0"])
    }
  #endif
}

/// A budget as given: whole USD, or `unlimited` for none. A value out of its range is refused with the other
/// settings, by its name and range.
struct BudgetOption: ExpressibleByArgument {
  /// Nil for `unlimited`.
  let usd: Int64?

  init(_ usd: Int64?) { self.usd = usd }

  init?(argument: String) {
    if argument == GatewaySettings.unlimited {
      usd = nil
    } else if let usd = Int64(argument) {
      self.usd = usd
    } else {
      return nil
    }
  }

  var defaultValueDescription: String { GatewaySettings.text(of: usd) }
}

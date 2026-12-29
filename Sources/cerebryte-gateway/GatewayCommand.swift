import ArgumentParser
import CerebryteCommandLine
import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebryteGateway
import CerebrytePreflight
import CerebryteProtocol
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
      Reads one line, without echoing it on a terminal; a credential is never an argument, since other users' \
      process listings show those. It is 1 to 4096 bytes of printable ASCII, with no space. Start the gateway \
      again for it to take effect.
      """)

  @OptionGroup var state: StateDirectoryOption

  func run() throws {
    try run(reading: Self.readStandardInput)
  }

  func run(reading: () -> ModelCredential?) throws {
    guard let credential = reading() else {
      throw ValidationError(
        "the credential is refused: it must be one line of 1 to 4096 bytes of printable ASCII, with no space."
      )
    }
    defer { credential.clear() }
    try CredentialFiles.write(credential, in: state.stateDir)
  }

  /// One line from standard input, without echo when it is a terminal, read into a buffer cleared before it is let
  /// go: nil for a line that is not a credential, or none. One byte longer than a credential may be, so that a
  /// longer one is refused rather than cut short.
  static func readStandardInput() -> ModelCredential? {
    var buffer = [CChar](repeating: 0, count: ModelCredential.maximumCount + 2)
    defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
    let prompt = isatty(STDIN_FILENO) == 1 ? "Credential: " : ""
    guard readpassphrase(prompt, &buffer, buffer.count, RPP_STDIN) != nil else { return nil }
    let count = strlen(buffer)
    return buffer.withUnsafeBytes { ModelCredential(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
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
      it runs. Each setting below is refused outside its range, and one set to other than its default is logged \
      as gateway_setting_changed at start (docs/operations.md, "Gateway settings"). Nothing carries a session to \
      the gateway yet: its link to the coordinator is still to come.
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(
    help: """
      The coordinator's address: plain HTTP to an IP address and port, such as http://192.0.2.10:23732 or \
      http://[2001:db8::10]:23732. Names, localhost among them, are refused.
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
      Bytes of a provider's reply the gateway holds for a model request at most; past them it cuts the reply. \
      From 1048576 (1 MiB) to 134217728 (128 MiB).
      """)
  var modelReplyMaxBytes = GatewaySettings().modelReplyMaxBytes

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
    settings.modelReplyMaxBytes = modelReplyMaxBytes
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
    do {
      _ = try coordinatorAddress
      try settings.validate()
    } catch {
      throw ValidationError("\(error)")
    }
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
    do throws(GatewayStartupError) {
      try await GatewayServer.run(
        stateDirectory: state.stateDir, coordinator: coordinator, routes: routes, settings: settings,
        clocks: clocks, logger: logger)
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

import ArgumentParser
import CerebryteCommandLine
import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebrytePreflight
import CerebryteProtocol
import CerebryteScrape
import CerebryteStorage
import CerebryteWorker
import Dispatch
import Foundation
import Logging

@main
struct WorkerCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-worker",
    abstract: "Run a Cerebryte worker agent.",
    version: CerebryteVersion.current,
    subcommands: [Preflight.self, Enroll.self, Run.self, HandOverClockReset.self]
  )

  static func main() async { await mainQuotingNothing() }
}

/// The state directory option every subcommand takes.
struct StateDirectoryOption: ParsableArguments {
  @Option(
    help: """
      Directory holding the worker's node key (node-hardware-key, or node-key), its database (worker.sqlite) \
      and its fleet trust (fleet-trust.json). Must exist, be owned by this user with no group or other \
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
    abstract: "Hand an enrollment bundle to the worker service and print the words to compare.",
    discussion: """
      `cerebryte-worker run` on the same state directory, not yet enrolled, takes the bundle up, creates the \
      node key itself and sends the request. Once the coordinator holds it, this prints 12 words: check that the \
      authority shows the same first six, then type the last six there to approve. The worker logs \
      enrollment_completed once it adopts the answer, or enrollment_failed (docs/spec/worker.md, "Enrollment"). \
      The bundle holds a single-use token: pass - to read it from standard input, since a value on the command \
      line is visible to other users' process listings. \(PreflightHelp.enroll)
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

  @Option(help: "How long to wait for the worker service to send the request.")
  var waitSeconds: Int64 = 120

  @OptionGroup var server: TimeServerOption

  @Flag(help: ArgumentHelp(PreflightHelp.acceptClockRisk))
  var acceptClockRisk = false

  func validate() throws {
    guard Token.isValid(nodeID) else { throw ValidationError("--node-id must be a roster name.") }
    guard waitSeconds > 0 else { throw ValidationError("--wait-seconds must be positive.") }
  }

  func run() async throws {
    try await run(
      preflight: .machine, logger: Logger(label: "cerebryte-worker"),
      standardError: { FileHandle.standardError.write(Data($0.utf8)) })
  }

  /// The enrollment, once preflight on `system` has passed, or failed only as `--accept-clock-risk` accepts.
  func run(preflight system: PreflightSystem, logger: Logger, standardError: (String) -> Void) async throws {
    try await NodePreflight.beforeEnrolling(
      "cerebryte-worker", on: system, timeServer: server.timeServer, acceptingClockRisk: acceptClockRisk,
      logger: logger,
      write: standardError)
    let line = bundle == "-" ? readLine(strippingNewline: true) ?? "" : bundle
    do {
      _ = try EnrollmentBundle(parsing: line.trimmingCharacters(in: .whitespacesAndNewlines))
    } catch {
      throw ValidationError("the bundle is refused: \(error.rawValue)")
    }
    let files = EnrollmentFiles(stateDirectory: state.stateDir)
    try files.handOff(
      EnrollmentHandoff(
        bundle: line.trimmingCharacters(in: .whitespacesAndNewlines), nodeID: nodeID,
        keyStorage: softwareKey ? .software : .hardware, confirmedAtConsole: confirmedAtConsole))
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
      the worker ended the enrollment: see enrollment_failed in its log (node_key_not_pinned if its state \
      directory holds a node key no pinned id has, which it keeps)
      """
    case .notTakenUp:
      """
      no worker took the bundle up: start `cerebryte-worker run` on this state directory; it takes the bundle \
      up when it starts
      """
    case .notSent:
      """
      the worker made the request, but the coordinator has not taken it yet: see the worker's log; it keeps \
      trying until the token closes
      """
    }
  }
}

struct HandOverClockReset: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "clock-reset",
    abstract: "Hand a signed clock reset to the worker service, for a worker no coordinator can relay it to.",
    discussion: """
      The reset is left in the state directory as \(ClockResetHandoff.name). `cerebryte-worker run` on that \
      directory takes it up at its next check, within 15 s, or when it starts, and applies it under the same \
      checks as one the coordinator relays (docs/spec/time.md, "Delivery"): it logs clock_reset_applied or \
      clock_reset_refused, and removes the file once it has applied it or refused it for good. The file carries \
      no authority: the reset's signatures do.
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "The signed clock-reset object, as a file, or - to read it from standard input.")
  var object: String

  @Option(help: "How long to wait for the worker service to take the reset up.")
  var waitSeconds: Int64 = 60

  func validate() throws {
    guard waitSeconds > 0 else { throw ValidationError("--wait-seconds must be positive.") }
  }

  func run() async throws {
    let bytes = try readObject()
    guard let parsed = try? SignedObject(parsing: bytes), parsed.header.objectType == .clockReset else {
      throw ValidationError("--object is not a signed clock-reset object.")
    }
    let handoff = ClockResetHandoff(stateDirectory: state.stateDir)
    try handoff.handOff(bytes)
    guard
      await handoff.awaitTakenUp(
        within: .seconds(waitSeconds), polling: .milliseconds(250), clock: ContinuousClock())
    else { throw HandOverClockResetError.notTakenUp }
    print(
      """
      The worker took the reset up. Its log says whether it applied it (clock_reset_applied) or refused it \
      (clock_reset_refused, with the reason).
      """)
  }

  /// At most one byte more than a reset may be, so a larger one is refused rather than read whole.
  private func readObject() throws -> Data {
    let limit = ClockResetHandoff.limit + 1
    let bytes: Data
    if object == "-" {
      bytes = FileHandle.standardInput.readData(ofLength: limit)
    } else {
      guard let handle = FileHandle(forReadingAtPath: object) else {
        throw ValidationError("--object \(object) cannot be read.")
      }
      defer { try? handle.close() }
      bytes = handle.readData(ofLength: limit)
    }
    guard bytes.count < limit else { throw ValidationError("--object is larger than any clock reset.") }
    return bytes
  }
}

enum HandOverClockResetError: Error, CustomStringConvertible {
  case notTakenUp

  var description: String {
    """
    no worker took the reset up within the wait, and it still waits in the state directory: a running worker \
    takes it up at its next check, a stopped one when it starts. A worker that refused it for a reason that \
    passes by itself, such as no roster held yet, tries it again at each check until it expires; one that cannot \
    read the file logs clock_reset_handoff_unreadable. The worker's log says which
    """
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

    /// **Development only**, hidden, and in debug builds alone: a file holding the offset in milliseconds, read
    /// again while the worker runs, to step a running worker's clock without changing the machine's.
    @Option(
      name: .customLong("clock-offset-file"), parsing: .unconditional,
      help: ArgumentHelp(
        """
        Development only: read the system clock at the offset this file holds, in milliseconds, ahead or behind \
        when negative, read again at most once a second while the worker runs. Refused unless the node trusts a \
        development fleet.
        """, visibility: .hidden))
    var systemClockOffsetFile: String?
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
    do {
      try settings.validate()
    } catch {
      throw ValidationError(error.description)
    }
    #if DEBUG
      let range = NodeClocks.systemClockOffsetRange
      guard range.contains(systemClockOffsetSeconds) else {
        throw ValidationError(
          "clock_offset_seconds is \(systemClockOffsetSeconds); it must be from \(range.lowerBound) to \(range.upperBound)"
        )
      }
      if systemClockOffsetFile != nil, systemClockOffsetSeconds != 0 {
        throw ValidationError("clock_offset_file and clock_offset_seconds cannot both be given")
      }
    #endif
  }

  #if DEBUG
    /// Warns of an offset other than 0, as of every setting not at its default.
    func warnOfSystemClockOffset(logger: Logger) {
      if systemClockOffsetFile != nil {
        // The path is the operator's own; the line says only that the offset comes from a file.
        logger.warning(
          "worker_setting_changed",
          metadata: ["setting": "clock_offset_file", "value": "set", "default": "none"])
      }
      guard systemClockOffsetSeconds != 0 else { return }
      logger.warning(
        "worker_setting_changed",
        metadata: ["setting": "clock_offset_seconds", "value": "\(systemClockOffsetSeconds)", "default": "0"])
    }

    /// Logs a new reading of the offset file: the offset it puts the clock at, or why it gives none.
    static func logSystemClockOffsetFile(_ reading: SystemClockOffsetFileReading, to logger: Logger) {
      switch reading {
      case .offset(let milliseconds):
        logger.info("clock_offset_file_read", metadata: ["offset_milliseconds": "\(milliseconds)"])
      case .refused(let problem):
        logger.warning("clock_offset_file_refused", metadata: ["reason": "\(problem.rawValue)"])
      }
    }
  #endif
}

struct Run: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Heartbeat, claim and run jobs until stopped with SIGINT or SIGTERM.",
    discussion: """
      A state directory that is not enrolled waits for `enroll` to hand it a bundle, then enrolls before it runs. \
      Each limit, alert threshold, clock setting and scrape setting below is refused outside its range, and one \
      set to other than its default is logged as worker_setting_changed at start (docs/operations.md).
      """)

  @OptionGroup var state: StateDirectoryOption

  @OptionGroup var clockGuard: ClockGuardOptions

  @Option(
    help: """
      The coordinator's address: plain HTTP to an IP address and port, such as http://192.0.2.10:23732 or \
      http://[2001:db8::10]:23732. Names, localhost among them, are refused.
      """)
  var coordinator = CoordinatorAddress.standard

  @Option(
    help: "Memory kept back from jobs for the system, in bytes. Default: computed from physical memory.")
  var systemReserveBytes: Int64?

  @Option(help: "Raise coordinator_unreachable once no heartbeat is accepted for this long.")
  var coordinatorUnreachableAfterSeconds = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds

  @Option(help: "Raise attempts_fenced_repeatedly once this many attempts are fenced within the window.")
  var fencedAttemptsCount = WorkerAlertThresholds.standard.fencedAttemptsCount

  @Option(help: "The window for --fenced-attempts-count.")
  var fencedAttemptsWindowSeconds = WorkerAlertThresholds.standard.fencedAttemptsWindowSeconds

  @Option(help: "Raise cancel_refused at most once per attempt within this long.")
  var cancelRefusedAlertIntervalSeconds = WorkerAlertThresholds.standard.cancelRefusedAlertIntervalSeconds

  @Option(
    help: "Raise prekey_unpublished once the coordinator has held no valid prekey of this node for this long."
  )
  var prekeyUnpublishedAfterSeconds = WorkerAlertThresholds.standard.prekeyUnpublishedAfterSeconds

  @Option(help: "Raise prekey_churn at most once within this long.")
  var prekeyChurnAlertIntervalSeconds = WorkerAlertThresholds.standard.prekeyChurnAlertIntervalSeconds

  @Option(help: "Keep a result in the outbox this long once the coordinator has answered it.")
  var answeredResultRetentionSeconds = WorkerLimits.standard.answeredResultRetentionSeconds

  @Option(help: "The longest Retry-After honored.")
  var retryAfterCeilingSeconds = WorkerLimits.standard.retryAfterCeilingSeconds

  @Option(help: "The least of the coordinator's maximum claim wait the worker takes.")
  var claimWaitMinimumSeconds = WorkerLimits.standard.claimWaitMinimumSeconds

  @Option(help: "The most of the coordinator's maximum claim wait the worker takes.")
  var claimWaitMaximumSeconds = WorkerLimits.standard.claimWaitMaximumSeconds

  @Option(help: "The first wait after a refusal for a request's time window.")
  var clockSkewBackoffFloorSeconds = WorkerLimits.standard.clockSkewBackoffFloorSeconds

  @Option(help: "The longest wait after refusals for a request's time window.")
  var clockSkewBackoffCapSeconds = WorkerLimits.standard.clockSkewBackoffCapSeconds

  @Option(
    help:
      "Answer a prekey id the coordinator names that this node does not hold at most once within this long.")
  var unknownPrekeyReplacementIntervalSeconds = WorkerLimits.standard.unknownPrekeyReplacementIntervalSeconds

  /// The machine's clocks, the guard on them made with the clock settings as given. A clock offset is refused
  /// here, before anything is opened, unless the state directory trusts a development fleet.
  var clocks: NodeClocks {
    get throws {
      #if DEBUG
        if let file = clockGuard.systemClockOffsetFile {
          do {
            return try .machine(
              settings: clockGuard.settings, markWriteInterval: ClockGuard.workerMarkWriteInterval,
              systemClockOffsetFile: file, inStateDirectory: state.stateDir
            ) { reading in
              ClockGuardOptions.logSystemClockOffsetFile(reading, to: Logger(label: "cerebryte-worker"))
            }
          } catch {
            throw ValidationError(error.description(of: "--clock-offset-file"))
          }
        }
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

  @Option(help: "Send the coordinator the worker's metrics this often.")
  var metricsReportIntervalSeconds = WorkerLimits.standard.metricsReportIntervalSeconds

  @Option(
    help: """
      While the roster is past its freshness bound, end the session this long after it opened, and open none. \
      From 300 to 43200.
      """)
  var staleRosterSessionMaximumAgeSeconds = WorkerLimits.standard.staleRosterSessionMaximumAgeSeconds

  @Option(
    help: """
      Close a session, then open a new one, before a request once less than this is left of the maximum age the \
      coordinator states, capped at a tenth of it. From 5 to 300.
      """)
  var sessionReopenMarginSeconds = WorkerLimits.standard.sessionReopenMarginSeconds

  @Option(
    help: """
      Send a session's close again this many times when no answer comes back, before opening the next. From 0 to 5.
      """)
  var sessionCloseRetries = WorkerLimits.standard.sessionCloseRetries

  @Option(
    help: """
      Estimate the clock's offset from the coordinator's from the narrowest of the latest this many heartbeat \
      exchanges. From 1 to 32.
      """)
  var clockOffsetWindow = WorkerLimits.standard.clockOffsetWindow

  @Option(
    help: """
      Start the clock offset estimate again for a step once an exchange's bounds are this far from the \
      estimate's, plus the drift allowed since. From 1 to 1000.
      """)
  var clockOffsetRestartFloorMilliseconds = WorkerLimits.standard.clockOffsetRestartFloorMilliseconds

  @Option(
    help: """
      Parts per million of the time since the estimate's exchange that the clocks may drift apart before an \
      exchange starts the clock offset estimate again. From 100 to 1000.
      """)
  var clockOffsetRestartDriftPpm = WorkerLimits.standard.clockOffsetRestartDriftPpm

  @Option(
    help: """
      Take no work after a start until the clock is within this many milliseconds of the coordinator's either \
      way, by the worker's own estimate. From 1000 to 60000, and over the step the estimate can miss: the restart \
      floor plus its drift over the window's heartbeats.
      """)
  var clockOffsetRefuseMilliseconds = WorkerLimits.standard.clockOffsetRefuseMilliseconds

  /// The scrape listener's address, parsed as the option is read: one it cannot take refuses the command.
  @Option(
    help: ArgumentHelp(
      """
      Serve the worker's metrics to a local scraper on this address and port, a loopback address only, as \
      127.0.0.1:9465 or [::1]:9465. The scraper presents the token in metrics-scrape-token in the state \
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

  var coordinatorAddress: CoordinatorAddress {
    get throws { try CoordinatorAddress(coordinator) }
  }

  var alertThresholds: WorkerAlertThresholds {
    get throws {
      try WorkerAlertThresholds(
        coordinatorUnreachableAfterSeconds: coordinatorUnreachableAfterSeconds,
        fencedAttemptsCount: fencedAttemptsCount, fencedAttemptsWindowSeconds: fencedAttemptsWindowSeconds,
        cancelRefusedAlertIntervalSeconds: cancelRefusedAlertIntervalSeconds,
        prekeyUnpublishedAfterSeconds: prekeyUnpublishedAfterSeconds,
        prekeyChurnAlertIntervalSeconds: prekeyChurnAlertIntervalSeconds)
    }
  }

  var limits: WorkerLimits {
    get throws {
      try WorkerLimits(
        answeredResultRetentionSeconds: answeredResultRetentionSeconds,
        retryAfterCeilingSeconds: retryAfterCeilingSeconds, claimWaitMinimumSeconds: claimWaitMinimumSeconds,
        claimWaitMaximumSeconds: claimWaitMaximumSeconds,
        clockSkewBackoffFloorSeconds: clockSkewBackoffFloorSeconds,
        clockSkewBackoffCapSeconds: clockSkewBackoffCapSeconds,
        unknownPrekeyReplacementIntervalSeconds: unknownPrekeyReplacementIntervalSeconds,
        metricsReportIntervalSeconds: metricsReportIntervalSeconds,
        staleRosterSessionMaximumAgeSeconds: staleRosterSessionMaximumAgeSeconds,
        sessionReopenMarginSeconds: sessionReopenMarginSeconds, sessionCloseRetries: sessionCloseRetries,
        clockOffsetWindow: clockOffsetWindow,
        clockOffsetRestartFloorMilliseconds: clockOffsetRestartFloorMilliseconds,
        clockOffsetRestartDriftPpm: clockOffsetRestartDriftPpm,
        clockOffsetRefuseMilliseconds: clockOffsetRefuseMilliseconds)
    }
  }

  func validate() throws {
    if let systemReserveBytes, systemReserveBytes < 0 {
      throw ValidationError("--system-reserve-bytes must not be negative.")
    }
    let coordinator: CoordinatorAddress
    do {
      coordinator = try coordinatorAddress
      _ = try alertThresholds
      _ = try limits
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
  /// worker's own requests would reach it, and the coordinator could not bind when it came back.
  private static func collides(_ address: ScrapeAddress, with coordinator: CoordinatorAddress) -> Bool {
    let components = URLComponents(url: coordinator.url, resolvingAgainstBaseURL: false)
    let host = (components?.percentEncodedHost ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    return address.collides(withHost: host, port: components?.port ?? 80)
  }

  func run() async throws {
    let logger = Logger(label: "cerebryte-worker")
    // A refused clock offset stops the start before the state directory is written to.
    let clocks = try clocks
    #if DEBUG
      clockGuard.warnOfSystemClockOffset(logger: logger)
    #endif
    let coordinator = try coordinatorAddress
    let alertThresholds = try alertThresholds
    let limits = try limits
    let stateDirectory = state.stateDir
    let systemReserveBytes = systemReserveBytes
    // Before anything in the state directory is made or opened, so a refused start changes none of it.
    if metricsListen != nil {
      try scrapeSettings.checkWaitCap()
      try WorkerEngine.checkDescriptors(scrape: scrapeSettings, in: DescriptorBudget.current())
    }
    // Made before anything starts, so a token that cannot be read or written stops the command.
    let scrape = try metricsListen.map { address in
      ScrapeListener.Configuration(
        address: address, token: try ScrapeToken.loadOrCreate(inStateDirectory: stateDirectory),
        settings: scrapeSettings)
    }
    let running = Task {
      let engine: WorkerEngine
      do throws(WorkerStartupError) {
        engine = try await WorkerStartup.open(
          stateDirectory: stateDirectory, coordinator: coordinator, systemReserveBytes: systemReserveBytes,
          alertThresholds: alertThresholds, limits: limits, detector: SystemCapacityDetector(),
          memory: SystemMemoryWatch(),
          clocks: clocks,
          clock: ContinuousClock(), logger: logger)
      } catch .stopped {
        return
      } catch {
        throw error
      }
      try await engine.run(scrape: scrape)
    }
    // Stopping leaves the worker as a crash would: whatever was running is recovered at the next start.
    let signals = [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler {
        logger.info("worker_stopping", metadata: ["signal": "\(number)"])
        running.cancel()
      }
      source.activate()
      return source
    }
    defer { signals.forEach { $0.cancel() } }
    try await running.value
  }
}

import ArgumentParser
import CerebryteCommandLine
import CerebryteCoordinator
import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebryteMetrics
import CerebrytePreflight
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Hummingbird
import Logging

@main
struct CoordinatorCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-coordinator",
    abstract: "Run the Cerebryte coordinator (queue and scheduling).",
    version: CerebryteVersion.current,
    subcommands: [Serve.self, Preflight.self, Enroll.self, RestoreSnapshot.self],
    defaultSubcommand: Serve.self
  )

  static func main() async { await mainQuotingNothing() }
}

/// The state directory option every subcommand takes.
struct StateDirectoryOption: ParsableArguments {
  @Option(
    help: """
      Directory holding the coordinator's database (coordinator.sqlite) and its snapshots, its fleet trust \
      (fleet-trust.json) and, once enrolled, its node key (node-hardware-key, or node-key). Must exist, be owned \
      by this user with no group or other permissions, and have no symbolic links in its path.
      """)
  var stateDir: String

  func validate() throws {
    // The working directory of a service is not something to rely on.
    guard stateDir.hasPrefix("/") else { throw ValidationError("--state-dir must be an absolute path.") }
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
    #endif
  }

  #if DEBUG
    /// Warns of an offset other than 0, as of every setting not at its default.
    func warnOfSystemClockOffset(logger: Logger) {
      guard systemClockOffsetSeconds != 0 else { return }
      logger.warning(
        "coordinator_setting_changed",
        metadata: ["setting": "clock_offset_seconds", "value": "\(systemClockOffsetSeconds)", "default": "0"])
    }
  #endif
}

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Serve the control API (the default).",
    discussion: """
      A setting other than its default is logged as coordinator_setting_changed at start \
      (docs/operations.md).
      """)

  @OptionGroup var state: StateDirectoryOption

  @OptionGroup var clockGuard: ClockGuardOptions

  @Option(
    help: """
      The one address to listen on, an IP address an interface of this Mac that is up holds, written out: a \
      loopback address, such as 127.0.0.1 or ::1, or one beyond loopback, such as 192.0.2.10 or 2001:db8::10. \
      Names, localhost among them, wildcards (0.0.0.0, ::), multicast and broadcast addresses, IPv4 addresses \
      written as IPv6, zone ids, and addresses no interface holds, link-local ones among them, are refused.
      """)
  var host = CoordinatorServer.defaultHost

  @Option(help: "Port to listen on.")
  var port = CoordinatorServer.defaultPort

  @Option(
    help: """
      Raise enrollment_without_token, and log enrollment_request_refused for each reason, at most once \
      within this long.
      """)
  var enrollmentAlertWindowSeconds = JobQueue.defaultEnrollmentLogWindow

  @Option(
    help: """
      Raise node_without_prekey once an alive node that may run jobs has held no valid prekey for this long.
      """)
  var nodeWithoutPrekeyAfterSeconds = JobQueue.defaultNodeWithoutPrekeyAfter

  @Option(
    help: """
      Offers of one job a node may refuse because its clock refuses new work before it is excluded from the job and \
      clock_refusals_repeated is raised. From 2 to 10.
      """)
  var clockRefusalsExclusionThreshold = JobQueue.defaultClockRefusalsExclusionThreshold

  @Option(
    help: """
      Mark a worker's metrics report stale, and leave its series out of the text output, once it was taken this \
      long ago.
      """)
  var nodeMetricsStaleAfterSeconds = JobQueue.defaultNodeMetricsStaleAfter

  @Option(
    help: """
      Estimate each node's clock offset from the narrowest of its latest this many heartbeat exchanges. From 1 \
      to 32.
      """)
  var clockOffsetWindow = JobQueue.defaultClockOffsetWindow

  @Option(
    help: """
      Start a node's clock offset estimate again for a step once an exchange's bounds are this far from the \
      estimate's, plus the drift allowed since. From 1 to 1000.
      """)
  var clockOffsetRestartFloorMilliseconds = JobQueue.defaultClockOffsetRestartFloor

  @Option(
    help: """
      Parts per million of the time since the estimate's exchange that a node's clock and the coordinator's may \
      drift apart before an exchange starts the estimate again. From 100 to 1000.
      """)
  var clockOffsetRestartDriftPpm = JobQueue.defaultClockOffsetRestartDriftPPM

  @Option(
    help: """
      Raise clock_offset_warning for a node whose clock is beyond this many milliseconds of the coordinator's, \
      either way, for clock_offset_samples readings in a row. From 250 to 30000.
      """)
  var clockOffsetWarnMilliseconds = ClockOffsetLimitSettings.defaults.warnMilliseconds

  @Option(
    help: """
      Give a node no new work while its clock is beyond this many milliseconds of the coordinator's, either way, \
      for clock_offset_samples readings in a row. From 1000 to 60000, and at least the warn limit.
      """)
  var clockOffsetRefuseMilliseconds = ClockOffsetLimitSettings.defaults.refuseMilliseconds

  @Option(help: "Readings in a row that move a node's clock standing, either way. From 1 to 20.")
  var clockOffsetSamples = ClockOffsetLimitSettings.defaults.samples

  @Option(
    help: """
      The warn limit for a vault node, in milliseconds; the lesser of it and the fleet's applies. From 250 to \
      30000.
      """)
  var clockOffsetVaultWarnMilliseconds = ClockOffsetLimitSettings.defaults.vaultWarnMilliseconds

  @Option(
    help: """
      The refuse limit for a vault node, in milliseconds; the lesser of it and the fleet's applies. From 1000 to \
      60000, and at least the vault warn limit.
      """)
  var clockOffsetVaultRefuseMilliseconds = ClockOffsetLimitSettings.defaults.vaultRefuseMilliseconds

  @Option(
    help: """
      Raise clock_offset_refused_share once more than this percentage of the alive nodes measured stand refused at \
      once, which points at the coordinator's own clock. From 10 to 99.
      """)
  var clockOffsetRefusedSharePercent = ClockOffsetLimitSettings.defaults.refusedSharePercent

  @Option(
    help: """
      The fewest alive nodes measured for clock_offset_refused_share_percent to count. From 2 to 1000.
      """)
  var clockOffsetRefusedShareMinNodes = ClockOffsetLimitSettings.defaults.refusedShareMinimumNodes

  @Option(
    help: """
      Log node_clock_unmeasured, and raise clock_unmeasured_nodes, once an alive node has been heard for \
      longer than this with its clock still unmeasured: no heartbeat exchange has completed, its readings \
      straddle the refuse limit, or too few beyond it have come in a row. See node_clock_offset_seconds and \
      node_clock_offset_bound_seconds. From 30 to 3600.
      """)
  var clockOffsetUnmeasuredAfterSeconds = JobQueue.defaultClockUnmeasuredAfter

  var clockOffsetLimits: ClockOffsetLimitSettings {
    var limits = ClockOffsetLimitSettings()
    limits.warnMilliseconds = clockOffsetWarnMilliseconds
    limits.refuseMilliseconds = clockOffsetRefuseMilliseconds
    limits.samples = clockOffsetSamples
    limits.vaultWarnMilliseconds = clockOffsetVaultWarnMilliseconds
    limits.vaultRefuseMilliseconds = clockOffsetVaultRefuseMilliseconds
    limits.refusedSharePercent = clockOffsetRefusedSharePercent
    limits.refusedShareMinimumNodes = clockOffsetRefusedShareMinNodes
    return limits
  }

  /// On or off.
  enum Switch: String, ExpressibleByArgument, CaseIterable {
    case on, off
  }

  @Option(
    help: """
      on or off: whether the text output, read or scraped, carries the series of the workers' reports. Turn it \
      off when the workers are scraped themselves, so nothing is counted twice.
      """)
  var metricsExportNodeReports = Switch.on

  /// The setting that turned sessions on, from before they were always required: refused, whatever it is given, so a
  /// coordinator set up with it is not run with it silently ignored.
  @Option(name: .customLong("require-sessions"), help: ArgumentHelp(visibility: .private))
  var removedRequireSessions: String?

  @Option(help: "Seconds a pending session waits for its finish.")
  var sessionPendingSeconds = SessionSettings().pendingSeconds

  @Option(help: "Seconds a session stays open with no frame either way; at most the default.")
  var sessionIdleSeconds = SessionSettings().idleSeconds

  @Option(help: "Seconds a session stays open at most; at most the default.")
  var sessionMaxAgeSeconds = SessionSettings().maximumAgeSeconds

  @Option(
    help: """
      Sessions one identity holds at most; at the limit its longest-idle one with no request being answered, or \
      its longest-idle one when each has one, is ended. From 2 to 16: a worker may hold a session for its claim \
      beside one for its other requests.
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
    help:
      "The window of session_refusal_alert_threshold, and the least time between two session_suite_below_floor alerts, two session_refused lines of one kind or two coordinator_key_load_failed lines of one cause, in seconds."
  )
  var sessionRefusalAlertWindowSeconds = SessionSettings().refusalAlertWindowSeconds

  @Option(
    help: """
      Connections the control API's listener holds open at most; past it, new ones wait until one closes. From \
      16 to 4096.
      """)
  var connectionsMax = ConnectionSettings().maximum

  @Option(
    help: """
      Connections the control API's listener holds open at most from one peer address other than a loopback \
      one; past it, the peer's new ones are closed unserved. Loopback peers are bounded by --connections-max \
      alone. From 2 to 4096.
      """)
  var connectionsPerPeerMax = ConnectionSettings().perPeerMaximum

  @Option(
    help: """
      Descriptors held back beside those open at the start and the listeners' sockets and connections, for the \
      database and the files serve reads. serve refuses to start when they and the listeners could \
      need more descriptors than it may open. From 32 to 1024.
      """)
  var descriptorsReserved = ConnectionSettings().descriptorsReserved

  @Option(
    help: """
      Seconds the control API's listener gives a request, headers and body, to arrive whole from its first byte; \
      past them it answers 408 and closes the connection. From 1 to 60.
      """)
  var requestReadSeconds = ConnectionSettings().requestReadSeconds

  @Option(
    help: """
      Seconds the control API's listener keeps a connection on which no request arrives or is answered, from when \
      it opens and between requests; a request waiting for its answer, such as a claim, is not idle, nor is a \
      connection whose answers wait to be sent. From 1 to 60.
      """)
  var connectionIdleSeconds = ConnectionSettings().idleSeconds

  @Option(
    help: """
      The allowance, in seconds, of the control API's listener's rate on answers: from when bytes of a \
      connection's answers begin to wait to be sent, the time --write-min-bytes-per-second does not hold them to. \
      From 1 to 60.
      """)
  var writeStallSeconds = ConnectionSettings().writeStallSeconds

  @Option(
    help: """
      Bytes a second the control API's listener holds a connection's waiting answers to, on average from when \
      they began to wait, past the allowance; a connection that falls short is closed. A client that reads its \
      answers at this rate or above is not closed by it; for one that pipelines its requests, keep this rate times \
      --write-stall-seconds at least about 300 KB. From 2048 to 1048576.
      """)
  var writeMinBytesPerSecond = ConnectionSettings().writeMinBytesPerSecond

  @Option(
    help: """
      Seconds the control API's listener lets bytes of a connection's answers wait to be sent without a break; \
      past them it closes the connection. serve refuses to start when a 4 MiB answer at \
      --write-min-bytes-per-second, plus --write-stall-seconds, would take longer. From 30 to 3600.
      """)
  var writeWaitMaxSeconds = ConnectionSettings().writeWaitMaxSeconds

  @Option(
    help: """
      Requests one identity has answered a minute at most, inside a session or a directory read outside one; past \
      it, each is refused rate_limited. From 60 to 6000.
      """)
  var rateLimitRequestsPerMinute = RateLimitSettings().requestsPerMinute

  @Option(
    help:
      "Hellos one identity has taken a minute at most; past it, each is refused rate_limited. From 2 to 120.")
  var rateLimitHandshakesPerMinute = RateLimitSettings().handshakesPerMinute

  @Option(
    help: """
      Checks of signatures nothing has authenticated yet run at once at most: a hello's, a gateway link's \
      sign-in's, an enrollment operation's the authority signs, and outside a session a directory read's or a \
      roster's, roster checkpoint's or clock reset's; past it, each is refused verification_busy. Twice the active \
      cores by default. From 1 to 256.
      """)
  var verificationsMax = RateLimitSettings().verificationsMaximum

  @Option(
    help: """
      Hellos and frames in flight on one gateway link at most, each waiting for its answer; past it, a routed hello \
      or frame is answered responder_unavailable. From 8 to 1024.
      """)
  var linkExchangesInFlight = LinkSettings().exchangesInFlight

  @Option(
    help: """
      Bytes written on one gateway link and not yet sent, at most; past it, a routed hello or frame is answered \
      responder_unavailable. From 8388608 to 536870912.
      """)
  var linkQueuedBytes = LinkSettings().queuedBytes

  @Option(
    help: """
      Frames of one routed session the coordinator forwards a second at most, closes included. From 4 to 256.
      """)
  var routedFramesPerSecond = LinkSettings().routedFramesPerSecond

  @Option(
    help: """
      Raise routed_frames_refused once more frames of one routed session than this are refused within the window. \
      From 10 to 10000.
      """)
  var routedFramesRefusedAlertThreshold = LinkSettings().routedFramesRefusedAlertThreshold

  @Option(help: "The window of routed_frames_refused_alert_threshold, in seconds. From 60 to 3600.")
  var routedFramesRefusedAlertWindowSeconds = LinkSettings().routedFramesRefusedAlertWindowSeconds

  @Option(
    help: """
      Seconds a hello or a frame sent on a gateway link waits for its answer; past them, it is answered \
      responder_unavailable. From 30 to 300.
      """)
  var linkExchangeSeconds = LinkSettings().exchangeSeconds

  @Option(
    help: """
      Seconds a gateway link has from its upgrade to send its sign-in; past them, it is closed with 1008. From 1 \
      to 60.
      """)
  var linkSignInSeconds = LinkSettings().signInSeconds

  /// The scrape listener's address, parsed as the option is read: one it cannot take refuses the command.
  @Option(
    help: ArgumentHelp(
      """
      Serve the metrics to a local scraper on this address and port, a loopback address only, as 127.0.0.1:9464 \
      or [::1]:9464. The scraper presents the token in metrics-scrape-token in the state directory, made on the \
      first start with it. Off unless given.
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
      The allowance, in seconds, of the scrape listener's rate on answers, as --write-stall-seconds is the control \
      API's.
      """)
  var metricsScrapeWriteStallSeconds = ScrapeSettings().writeStallSeconds

  @Option(
    help: """
      Bytes a second the scrape listener holds a connection's waiting answers to past the allowance, as \
      --write-min-bytes-per-second does the control API's.
      """)
  var metricsScrapeWriteMinBytesPerSecond = ScrapeSettings().writeMinBytesPerSecond

  @Option(
    help: """
      Seconds the scrape listener lets bytes of a connection's answers wait to be sent without a break, checked \
      at the start against its rate and allowance as --write-wait-max-seconds is.
      """)
  var metricsScrapeWriteWaitMaxSeconds = ScrapeSettings().writeWaitMaxSeconds

  @Option(help: "Log clock_reset_refused at most once within this long for each reason, in seconds.")
  var clockResetRefusalLogWindowSeconds = CoordinatorServer.defaultClockResetRefusalLogWindow

  @Option(
    help: """
      Seconds between two checks that an interface that is up still holds the address each listener is bound to. \
      From 1 to 300.
      """)
  var listenerAddressCheckIntervalSeconds = CoordinatorServer.defaultListenerAddressCheckInterval

  private static func scrapeAddress(_ text: String) throws -> ScrapeAddress {
    do {
      return try ScrapeAddress(parsing: text)
    } catch {
      throw ValidationError(error.reason)
    }
  }

  /// The scrape listener's settings as given.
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

  /// The machine's clocks, the guard on them made with the clock settings as given. A clock offset is refused
  /// here, before anything is opened, unless the state directory trusts a development fleet.
  var clocks: NodeClocks {
    get throws {
      #if DEBUG
        do {
          return try .machine(
            settings: clockGuard.settings, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval,
            systemClockOffsetSeconds: clockGuard.systemClockOffsetSeconds, inStateDirectory: state.stateDir)
        } catch {
          throw ValidationError(error.description)
        }
      #else
        .machine(settings: clockGuard.settings, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
      #endif
    }
  }

  /// The session settings as given.
  var sessionSettings: SessionSettings {
    var settings = SessionSettings()
    settings.pendingSeconds = sessionPendingSeconds
    settings.idleSeconds = sessionIdleSeconds
    settings.maximumAgeSeconds = sessionMaxAgeSeconds
    settings.perIdentity = sessionsPerIdentity
    settings.total = sessionsTotal
    settings.pending = sessionsPending
    settings.refusalAlertThreshold = sessionRefusalAlertThreshold
    settings.refusalAlertWindowSeconds = sessionRefusalAlertWindowSeconds
    return settings
  }

  /// The connection settings as given.
  var connectionSettings: ConnectionSettings {
    var settings = ConnectionSettings()
    settings.maximum = connectionsMax
    settings.perPeerMaximum = connectionsPerPeerMax
    settings.descriptorsReserved = descriptorsReserved
    settings.requestReadSeconds = requestReadSeconds
    settings.idleSeconds = connectionIdleSeconds
    settings.writeStallSeconds = writeStallSeconds
    settings.writeMinBytesPerSecond = writeMinBytesPerSecond
    settings.writeWaitMaxSeconds = writeWaitMaxSeconds
    return settings
  }

  /// The rate limit settings as given.
  var rateLimitSettings: RateLimitSettings {
    var settings = RateLimitSettings()
    settings.requestsPerMinute = rateLimitRequestsPerMinute
    settings.handshakesPerMinute = rateLimitHandshakesPerMinute
    settings.verificationsMaximum = verificationsMax
    return settings
  }

  /// The gateway link settings as given.
  var linkSettings: LinkSettings {
    var settings = LinkSettings()
    settings.exchangesInFlight = linkExchangesInFlight
    settings.queuedBytes = linkQueuedBytes
    settings.routedFramesPerSecond = routedFramesPerSecond
    settings.routedFramesRefusedAlertThreshold = routedFramesRefusedAlertThreshold
    settings.routedFramesRefusedAlertWindowSeconds = routedFramesRefusedAlertWindowSeconds
    settings.exchangeSeconds = linkExchangeSeconds
    settings.signInSeconds = linkSignInSeconds
    return settings
  }

  func validate() throws {
    guard removedRequireSessions == nil else {
      throw ValidationError(
        """
        --require-sessions was removed: sessions are always required, so leave it out; see docs/operations.md, \
        "Going back to an older engine"
        """)
    }
    do {
      _ = try CoordinatorServer.ListenerHost(host)
    } catch {
      throw ValidationError(error.description)
    }
    try Self.check(
      "enrollment_alert_window_seconds", enrollmentAlertWindowSeconds, JobQueue.enrollmentLogWindowRange)
    try Self.check(
      "node_without_prekey_after_seconds", nodeWithoutPrekeyAfterSeconds, JobQueue.nodeWithoutPrekeyAfterRange
    )
    try Self.check(
      "clock_refusals_exclusion_threshold", clockRefusalsExclusionThreshold,
      JobQueue.clockRefusalsExclusionThresholdRange)
    try Self.check(
      "node_metrics_stale_after_seconds", nodeMetricsStaleAfterSeconds, JobQueue.nodeMetricsStaleAfterRange)
    try Self.check("clock_offset_window", clockOffsetWindow, JobQueue.clockOffsetWindowRange)
    try Self.check(
      "clock_offset_unmeasured_after_seconds", clockOffsetUnmeasuredAfterSeconds,
      JobQueue.clockUnmeasuredAfterRange)
    try Self.check(
      "clock_offset_restart_floor_milliseconds", clockOffsetRestartFloorMilliseconds,
      JobQueue.clockOffsetRestartFloorRange)
    try Self.check(
      "clock_offset_restart_drift_ppm", clockOffsetRestartDriftPpm, JobQueue.clockOffsetRestartDriftRange)
    do {
      try clockOffsetLimits.validate(
        window: clockOffsetWindow, restartFloorMilliseconds: clockOffsetRestartFloorMilliseconds,
        restartDriftPPM: clockOffsetRestartDriftPpm)
    } catch {
      throw ValidationError(error.description)
    }
    try Self.check(
      "clock_reset_refusal_log_window_seconds", clockResetRefusalLogWindowSeconds,
      CoordinatorServer.clockResetRefusalLogWindowRange)
    try Self.check(
      "listener_address_check_interval_seconds", listenerAddressCheckIntervalSeconds,
      CoordinatorServer.listenerAddressCheckIntervalRange)
    do {
      try sessionSettings.validate()
      try connectionSettings.validate()
      try rateLimitSettings.validate()
      try linkSettings.validate()
      try scrapeSettings.validate()
    } catch let error as CustomStringConvertible & Error {
      throw ValidationError(error.description)
    }
    if let metricsListen, metricsListen.collides(withHost: host, port: port) {
      throw ValidationError(
        """
        --metrics-listen is \(metricsListen), the control API's own address and port (--host \(host), --port \(port)); \
        give the scrape listener a port of its own
        """)
    }
  }

  private static func check(_ name: String, _ seconds: Int64, _ allowed: ClosedRange<Int64>) throws {
    guard allowed.contains(seconds) else {
      throw ValidationError(
        """
        \(name) is \(seconds); it must be from \(allowed.lowerBound) to \(allowed.upperBound)
        """)
    }
  }

  func run() async throws {
    // fleet-trust.json in the state directory is required; the stored roster chain is re-verified from
    // version 1, and a chain that fails stops the start.
    let logger = Logger(label: "cerebryte-coordinator")
    // A refused clock offset stops the start before the state directory is written to.
    let clocks = try clocks
    #if DEBUG
      clockGuard.warnOfSystemClockOffset(logger: logger)
    #endif
    // Before anything in the state directory is made or opened, so a refused start changes none of it.
    try connectionSettings.checkWaitCap()
    if metricsListen != nil { try scrapeSettings.checkWaitCap() }
    try connectionSettings.checkDescriptors(
      scrape: metricsListen.map { _ in scrapeSettings }, in: DescriptorBudget.current())
    // The token file is checked, or made, before anything else is opened.
    let scrape = try metricsListen.map { address in
      ScrapeListener.Configuration(
        address: address, token: try ScrapeToken.loadOrCreate(inStateDirectory: state.stateDir),
        settings: scrapeSettings)
    }
    let metrics = MetricRegistry(
      role: .coordinator, nodeID: nil, startedAt: clocks.system.now().timeIntervalSince1970)
    let alerts = AlertSink(metrics: metrics, clock: clocks.system, logger: logger)
    let opened = try await CoordinatorServer.openQueue(
      stateDirectory: state.stateDir, clocks: clocks, sleeper: ContinuousClock(),
      alerts: alerts.queueAlerts, metrics: metrics, logger: logger,
      enrollmentLogWindow: enrollmentAlertWindowSeconds,
      nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfterSeconds,
      clockRefusalsExclusionThreshold: clockRefusalsExclusionThreshold,
      nodeMetricsStaleAfter: nodeMetricsStaleAfterSeconds,
      exportsNodeReports: metricsExportNodeReports == .on,
      clockOffsetWindow: clockOffsetWindow,
      clockOffsetRestartFloor: clockOffsetRestartFloorMilliseconds,
      clockOffsetRestartDriftPPM: clockOffsetRestartDriftPpm, clockOffsetLimits: clockOffsetLimits,
      clockUnmeasuredAfter: clockOffsetUnmeasuredAfterSeconds
    )
    let queue = opened.queue
    await CoordinatorIdentityCheck.log(stateDirectory: state.stateDir, queue: queue, logger: logger)
    let enrollment = EnrollmentService(
      enrollment: CoordinatorEnrollment.make(
        stateDirectory: state.stateDir, queue: queue, clockGuard: opened.clockGuard, alerts: alerts,
        logger: logger),
      sleeper: ContinuousClock(), logger: logger)
    let stateDirectory = state.stateDir
    try await CoordinatorServer.makeApplication(
      queue: queue, clockGuard: opened.clockGuard, alerts: alerts,
      configuration: .init(host: host, port: port),
      sessionSettings: sessionSettings, connectionSettings: connectionSettings,
      rateLimitSettings: rateLimitSettings, linkSettings: linkSettings,
      responderKey: { _ in try NodeKey.load(in: stateDirectory) },
      scrape: scrape,
      clockResetRefusalLogWindow: clockResetRefusalLogWindowSeconds,
      listenerAddressCheckInterval: listenerAddressCheckIntervalSeconds, logger: logger,
      services: [enrollment]
    ).runService()
  }
}

struct Enroll: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Hand an enrollment bundle to the coordinator service and print the words to compare.",
    discussion: """
      `cerebryte-coordinator serve` on the same state directory, not yet enrolled, takes the bundle up, creates \
      the coordinator's node key itself and sends the request to its own queue. Once the request is held, this \
      prints 12 words: check that the authority shows the same first six, then type the last six there to \
      approve. The coordinator logs enrollment_completed once it adopts the answer, or enrollment_failed \
      (docs/spec/enrollment.md, "The coordinator"). The bundle holds a single-use token: pass - to read it from \
      standard input, since a value on the command line is visible to other users' process listings. \
      \(PreflightHelp.enroll)
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "The enrollment bundle, or - to read it from standard input.")
  var bundle: String

  @Option(name: .customLong("node-id"), help: "The coordinator's node id the bundle's token grants.")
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

  @Option(help: "How long to wait for the coordinator service to send the request.")
  var waitSeconds: Int64 = 120

  @OptionGroup var server: TimeServerOption

  @Flag(help: ArgumentHelp(PreflightHelp.acceptClockRisk))
  var acceptClockRisk = false

  func validate() throws {
    guard Token.isValid(nodeID) else { throw ValidationError("--node-id must be a roster name.") }
    guard waitSeconds > 0 else { throw ValidationError("--wait-seconds must be positive.") }
  }

  /// What is handed to the service for `line`, refused when it is not a bundle.
  func handoff(from line: String) throws -> EnrollmentHandoff {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    do {
      _ = try EnrollmentBundle(parsing: trimmed)
    } catch {
      throw ValidationError("the bundle is refused: \(error.rawValue)")
    }
    return EnrollmentHandoff(
      bundle: trimmed, nodeID: nodeID, keyStorage: softwareKey ? .software : .hardware,
      confirmedAtConsole: confirmedAtConsole)
  }

  func run() async throws {
    try await run(
      preflight: .machine, logger: Logger(label: "cerebryte-coordinator"),
      standardError: { FileHandle.standardError.write(Data($0.utf8)) })
  }

  /// The enrollment, once preflight on `system` has passed, or failed only as `--accept-clock-risk` accepts.
  func run(preflight system: PreflightSystem, logger: Logger, standardError: (String) -> Void) async throws {
    try await NodePreflight.beforeEnrolling(
      "cerebryte-coordinator", on: system, timeServer: server.timeServer, acceptingClockRisk: acceptClockRisk,
      logger: logger,
      write: standardError)
    let line = bundle == "-" ? readLine(strippingNewline: true) ?? "" : bundle
    let files = EnrollmentFiles(stateDirectory: state.stateDir)
    // The trust file is the coordinator's before it enrolls; the service refuses the bundle once it is enrolled.
    try files.handOff(try handoff(from: line), trustMeansEnrolled: false)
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
      the coordinator ended the enrollment: see enrollment_failed in its log (already_enrolled if it is enrolled; \
      node_key_not_pinned if its state directory holds a node key no pinned id has, which it keeps: see \
      docs/operations.md, "The coordinator's identity")
      """
    case .notTakenUp:
      """
      no coordinator took the bundle up: start `cerebryte-coordinator serve` on this state directory; it takes \
      the bundle up while it serves
      """
    case .notSent:
      """
      the coordinator made the request, but its queue has not taken it yet: see the coordinator's log; it keeps \
      trying until the token closes
      """
    }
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

struct RestoreSnapshot: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Replace the coordinator database with a snapshot. Stop the coordinator first.",
    discussion: """
      Restores the named snapshot, or the newest one. The current database is first saved as a new \
      pre-restore snapshot, so running this again without --snapshot undoes it. Rosters and the roster \
      checkpoint newer than the snapshot's are carried forward, re-verified against fleet-trust.json in the \
      state directory, so a restore never moves the roster back.
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "Snapshot file name, as listed in the snapshots directory. Default: the newest.")
  var snapshot: String?

  func run() throws {
    let result = try Snapshots.restore(
      CoordinatorDatabase.kind, in: state.stateDir, snapshot: snapshot,
      at: wholeSeconds(SystemWallClock().now()), trust: try FleetTrustFile.load(from: state.stateDir))
    print("Restored \(result.restored); the previous database is saved as \(result.savedCurrentAs).")
    if let rosters = result.rosters { print(Self.describe(rosters)) }
  }

  static func describe(_ carry: RosterCarry) -> String {
    var lines: [String] = []
    if let first = carry.versions.first, let last = carry.versions.last {
      lines.append("Carried roster versions \(first) to \(last) forward.")
    }
    if carry.checkpointCarried { lines.append("Carried the newer roster checkpoint forward.") }
    if let stopped = carry.stopped {
      lines.append("Stopped carrying at \(stopped): publish it and the rosters after it again.")
    }
    return lines.isEmpty ? "No newer rosters to carry forward." : lines.joined(separator: "\n")
  }
}

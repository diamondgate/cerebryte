import CerebryteTestSupport
import Foundation
import Testing

#if os(macOS)
  // `serve` parses its settings, and the command tests check the values parsed. These run the built
  // `cerebryte-coordinator serve` as a real process, with every setting of one group away from its default, and read
  // the settings back from the `coordinator_setting_changed` lines the engine logs from the values it was given. A
  // `run()` that dropped one, leaving it at its default, fails its group's test. The executable is built on macOS
  // alone.
  //
  // Not covered: the development-only `--clock-offset-seconds`, whose line the command logs itself, before it hands
  // the offset over, so it would prove nothing.

  /// A fresh state directory holding a development fleet's trust file, in a directory that also takes `serve`'s
  /// output.
  func serveStateDirectory() throws -> (directory: TemporaryDirectory, state: String) {
    let directory = try TemporaryDirectory()
    let state = directory.file("state")
    guard mkdir(state, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    try Fleet().writeTrustFile(in: state)
    return (directory, state)
  }

  /// `serve` in a fresh state directory holding a development fleet's trust file, with `arguments` and its control
  /// API on `port`, by default one of the system's choosing, under `descriptorLimit` if one is given.
  func launchServe(_ arguments: [String], port: Int = 0, descriptorLimit: Int64? = nil) throws
    -> LaunchedExecutable
  {
    try launchServe(arguments, in: try serveStateDirectory(), port: port, descriptorLimit: descriptorLimit)
  }

  /// `serve` on `serve`'s state directory, as ``launchServe(_:port:descriptorLimit:)`` runs it.
  func launchServe(
    _ arguments: [String], in serve: (directory: TemporaryDirectory, state: String), port: Int = 0,
    descriptorLimit: Int64? = nil
  ) throws -> LaunchedExecutable {
    try LaunchedExecutable(
      "cerebryte-coordinator",
      arguments: ["serve", "--state-dir", serve.state, "--port", "\(port)"] + arguments,
      outputIn: serve.directory, keeping: serve.directory, descriptorLimit: descriptorLimit)
  }

  /// Each option as `--name value`, and the setting it is logged as: its name, with `_` for `-`.
  private func options(_ settings: [(name: String, value: String)]) -> (
    arguments: [String], changed: [String: String]
  ) {
    (
      settings.flatMap { ["--\($0.name)", $0.value] },
      Dictionary(
        uniqueKeysWithValues: settings.map { ($0.name.replacingOccurrences(of: "-", with: "_"), $0.value) })
    )
  }

  /// Settings by name, with their values as logged.
  private typealias Settings = [String: String]

  /// The settings `serve` logs as changed, once its `listeners` servers listen: the engine logs every setting before
  /// it starts them.
  private func settingsLogged(by process: LaunchedExecutable, listeners: Int = 1) async throws -> Settings {
    let lines = try await process.lines { $0.listeningAddresses.count == listeners }
    return lines.changedSettings("coordinator_setting_changed")
  }

  private func expectServeHandsOver(_ settings: [(name: String, value: String)]) async throws {
    let (arguments, changed) = options(settings)
    let process = try launchServe(arguments)
    #expect(try await settingsLogged(by: process) == changed)
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsClockGuardSettingsToTheGuard() async throws {
    try await expectServeHandsOver([
      ("clock-backwards-limit-seconds", "7"), ("clock-step-settle-seconds", "31"),
      ("clock-drift-drain-ppm", "501"), ("clock-read-spread-milliseconds", "11"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsAlertAndStalenessSettingsToTheQueue() async throws {
    try await expectServeHandsOver([
      ("enrollment-alert-window-seconds", "901"), ("node-without-prekey-after-seconds", "31"),
      ("clock-refusals-exclusion-threshold", "4"), ("node-metrics-stale-after-seconds", "181"),
      ("metrics-export-node-reports", "off"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsClockOffsetEstimateSettingsToTheQueue() async throws {
    try await expectServeHandsOver([
      ("clock-offset-window", "9"), ("clock-offset-restart-floor-milliseconds", "6"),
      ("clock-offset-restart-drift-ppm", "501"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsClockOffsetLimitsToTheQueue() async throws {
    try await expectServeHandsOver([
      ("clock-offset-warn-milliseconds", "1001"), ("clock-offset-refuse-milliseconds", "5001"),
      ("clock-offset-samples", "4"), ("clock-offset-vault-warn-milliseconds", "1002"),
      ("clock-offset-vault-refuse-milliseconds", "2001"), ("clock-offset-refused-share-percent", "51"),
      ("clock-offset-refused-share-min-nodes", "4"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsSessionSettingsToTheSessions() async throws {
    try await expectServeHandsOver([
      ("session-pending-seconds", "31"), ("session-idle-seconds", "3599"),
      ("session-max-age-seconds", "43199"),
      ("sessions-per-identity", "5"), ("sessions-total", "257"), ("sessions-pending", "65"),
      ("session-refusal-alert-threshold", "21"), ("session-refusal-alert-window-seconds", "61"),
    ])
  }

  /// The setting that turned sessions on is gone, as sessions are always required: `serve` given it, as one set up
  /// before would be, refuses to start and says why, rather than run with it ignored.
  @Test(.timeLimit(.minutes(1)), arguments: ["on", "off"])
  func serveRefusesTheRemovedSessionsSetting(value: String) async throws {
    let process = try launchServe(["--require-sessions", value])
    #expect(try await process.exitStatus() == 64)
    #expect(
      process.output.contains(
        "--require-sessions was removed: sessions are always required, so leave it out; see docs/operations.md, "
          + "\"Going back to an older engine\""))
    #expect(!process.output.contains("coordinator_setting_changed"))
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsConnectionSettingsToTheListeners() async throws {
    try await expectServeHandsOver([
      ("connections-max", "129"), ("descriptors-reserved", "65"), ("request-read-seconds", "11"),
      ("connection-idle-seconds", "16"), ("write-stall-seconds", "31"),
      ("write-min-bytes-per-second", "16385"),
      ("write-wait-max-seconds", "301"),
    ])
  }

  /// `serve` with a cap on how long answers may wait that a 4 MiB answer at the rate as configured, after the
  /// allowance, would outlast does not start, says why, and changes nothing in its state directory: the check comes
  /// before anything there is made or opened, as the descriptor check does. The scrape listener's cap is checked
  /// when it has one, against its own rate.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (["--write-wait-max-seconds", "285"], "write_wait_max_seconds is 285"),
      (
        ["--metrics-listen", "127.0.0.1:1", "--metrics-scrape-write-min-bytes-per-second", "2048"],
        "metrics_scrape_write_wait_max_seconds is 300"
      ),
    ])
  func serveDoesNotStartWithACapTheLargestAnswerAtTheRateOutlasts(arguments: [String], refusal: String)
    async throws
  {
    let serve = try serveStateDirectory()
    let before = try contents(ofDirectory: serve.state)
    let process = try launchServe(arguments, in: serve)
    let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
      try await process.lines { _ in false }
    }
    #expect(ended.status != 0)
    #expect(ended.output.contains(refusal), "\(ended.output)")
    #expect(ended.output.contains("so a client reading at the rate would be closed"))
    #expect(!ended.output.contains("coordinator_setting_changed"))
    #expect(try contents(ofDirectory: serve.state) == before)
  }

  /// Without a scrape listener, its settings are not held to the check: there is nothing to close, and `serve`
  /// starts.
  @Test(.timeLimit(.minutes(1))) func serveWithoutAScrapeListenerDoesNotCheckItsCap() async throws {
    let process = try launchServe(["--metrics-scrape-write-min-bytes-per-second", "2048"])
    let lines = try await process.lines { $0.listeningAddresses.count == 1 }
    #expect(lines.listeningAddresses.count == 1)
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsRateLimitSettingsToTheLimits() async throws {
    try await expectServeHandsOver([
      ("rate-limit-requests-per-minute", "601"), ("rate-limit-handshakes-per-minute", "13"),
      ("verifications-max", "3"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsLinkSettingsToTheLinksAndTheSessions() async throws {
    try await expectServeHandsOver([
      ("link-exchanges-in-flight", "9"), ("link-queued-bytes", "8388609"), ("routed-frames-per-second", "5"),
      ("routed-frames-refused-alert-threshold", "11"), ("routed-frames-refused-alert-window-seconds", "61"),
      ("link-exchange-seconds", "31"), ("link-sign-in-seconds", "2"),
    ])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsClockResetRefusalLogWindowToTheClockAPI() async throws {
    try await expectServeHandsOver([("clock-reset-refusal-log-window-seconds", "61")])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsListenerAddressCheckIntervalToTheCheck() async throws {
    try await expectServeHandsOver([("listener-address-check-interval-seconds", "11")])
  }

  @Test(.timeLimit(.minutes(1))) func serveHandsItsMetricsListenerAndItsSettingsToTheScrapeListener()
    async throws
  {
    let (arguments, changed) = options([
      ("metrics-scrape-cache-seconds", "2"), ("metrics-scrape-refusal-log-window-seconds", "61"),
      ("metrics-scrape-connections-max", "9"), ("metrics-scrape-write-stall-seconds", "31"),
      ("metrics-scrape-write-min-bytes-per-second", "16385"),
      ("metrics-scrape-write-wait-max-seconds", "301"),
    ])
    let (process, _) = try await launchListening(on: "127.0.0.1") { port in
      try launchServe(["--metrics-listen", "127.0.0.1:\(port)"] + arguments)
    }
    #expect(try await settingsLogged(by: process, listeners: 2) == changed)
  }

  @Test(.timeLimit(.minutes(1))) func serveListensOnTheHostAndPortGiven() async throws {
    let (process, port) = try await launchListening(on: "::1") { port in
      try launchServe(["--host", "::1"], port: port)
    }
    #expect(process.lines.listeningAddresses == ["::1:\(port)"])
  }

  /// A port found free but taken before `serve` binds it is the expected race: the next port is tried.
  @Test(.timeLimit(.minutes(1))) func aMetricsPortTakenBeforeServeBindsItIsRetriedOnAnother() async throws {
    let held = try HeldLoopbackPort(on: "127.0.0.1")
    var offered = [held.port]
    let (process, port) = try await launchListening(
      on: "127.0.0.1",
      ports: { offered.isEmpty ? try freeLoopbackPort(on: "127.0.0.1") : offered.removeFirst() }
    ) { port in try launchServe(["--metrics-listen", "127.0.0.1:\(port)"]) }
    #expect(port != held.port)
    #expect(process.lines.listens(on: "127.0.0.1:\(port)"))
  }

  /// Ports taken every time end the launch: each attempt's process exits with the refusal, and no attempt follows the
  /// last. A retry with no limit is stopped, and failed, at the first launch too many.
  @Test(.timeLimit(.minutes(1))) func metricsPortsTakenEveryTimeFailTheLaunch() async throws {
    let held = try HeldLoopbackPort(on: "127.0.0.1")
    let attempts = 3
    var launched: [LaunchedExecutable] = []
    let failure = await #expect(throws: LaunchedExecutable.LaunchFailed.self) {
      _ = try await launchListening(on: "127.0.0.1", attempts: attempts, ports: { held.port }) { port in
        try #require(launched.count < attempts, "launched again after the last attempt")
        let process = try launchServe(["--metrics-listen", "127.0.0.1:\(port)"])
        launched.append(process)
        return process
      }
    }
    #expect(launched.count == attempts)
    for process in launched {
      #expect(try await process.exitStatus() == EXIT_FAILURE)
      #expect(process.output.contains("Address already in use"))
    }
    let taken = Array(repeating: held.port, count: attempts)
    #expect(failure?.reason == "every port tried on 127.0.0.1 was taken first: \(taken)")
  }
#endif

// The harness reads the default log handler's lines.

@Test(.timeLimit(.minutes(1))) func logLinesAreReadWithTheirMetadataAndMessage() throws {
  let setting = try #require(
    LogLine(
      "2026-12-22T18:44:03-0600 warning cerebryte-coordinator: default=120 setting=clock_step_settle_seconds "
        + "value=31 [CerebryteCoordinator] coordinator_setting_changed"))
  #expect(setting.level == "warning")
  #expect(setting.metadata == ["default": "120", "setting": "clock_step_settle_seconds", "value": "31"])
  #expect(setting.message == "coordinator_setting_changed")
  let spaced = try #require(
    LogLine(
      "2026-12-22T18:51:17-0600 warning cerebryte-worker: error=Client error - it said [x] no=1 "
        + "[CerebryteWorker] coordinator_request_failed"))
  #expect(spaced.metadata == ["error": "Client error - it said [x]", "no": "1"])
  #expect(spaced.message == "coordinator_request_failed")
  let listening = try #require(
    LogLine(
      "2026-12-22T18:44:03-0600 info cerebryte-coordinator: [HummingbirdCore] Server started and listening on "
        + "::1:58744"))
  #expect(listening.metadata.isEmpty)
  #expect([listening].listeningAddresses == ["::1:58744"])
  #expect(LogLine("Error: bind(descriptor:ptr:bytes:): Address already in use) (errno: 48)") == nil)
}

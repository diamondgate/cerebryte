import ArgumentParser
import CerebryteCoordinator
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteQueue
import CerebryteScrape
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte_coordinator

private let stateDir = ["--state-dir", "/private/tmp/coordinator"]

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheEnrollmentAlertWindowIsTheDefault() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.enrollmentAlertWindowSeconds == JobQueue.defaultEnrollmentLogWindow)
  #expect(serve.enrollmentAlertWindowSeconds == 900)
}

/// Each end of the range is allowed, and a value between.
@Test(.timeLimit(.minutes(1)), arguments: [60, 120, 86_400] as [Int64])
func anEnrollmentAlertWindowInRangeIsTaken(seconds: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--enrollment-alert-window-seconds", "\(seconds)"])
  #expect(serve.enrollmentAlertWindowSeconds == seconds)
}

@Test(.timeLimit(.minutes(1))) func theEnrollmentAlertWindowIsInTheHelp() {
  #expect(Serve.helpMessage(columns: 400).contains("--enrollment-alert-window-seconds"))
}

/// A window outside its range refuses the command before anything is opened, naming the setting and its
/// range.
@Test(.timeLimit(.minutes(1)), arguments: [0, 59, 86_401, -1] as [Int64])
func anEnrollmentAlertWindowOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--enrollment-alert-window-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error)
      == "enrollment_alert_window_seconds is \(seconds); it must be from 60 to 86400"
  }
}

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheNodeWithoutPrekeyWaitIsTheDefault() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.nodeWithoutPrekeyAfterSeconds == JobQueue.defaultNodeWithoutPrekeyAfter)
  #expect(serve.nodeWithoutPrekeyAfterSeconds == 30)
}

/// Each end of the range is allowed, and a value between.
@Test(.timeLimit(.minutes(1)), arguments: [30, 60, 3_600] as [Int64])
func aNodeWithoutPrekeyWaitInRangeIsTaken(seconds: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--node-without-prekey-after-seconds", "\(seconds)"])
  #expect(serve.nodeWithoutPrekeyAfterSeconds == seconds)
}

@Test(.timeLimit(.minutes(1))) func theNodeWithoutPrekeyWaitIsInTheHelp() {
  #expect(Serve.helpMessage(columns: 400).contains("--node-without-prekey-after-seconds"))
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 29, 3_601, -1] as [Int64])
func aNodeWithoutPrekeyWaitOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--node-without-prekey-after-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error)
      == "node_without_prekey_after_seconds is \(seconds); it must be from 30 to 3600"
  }
}

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheClockRefusalThresholdIsTheDefault() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.clockRefusalsExclusionThreshold == JobQueue.defaultClockRefusalsExclusionThreshold)
  #expect(serve.clockRefusalsExclusionThreshold == 3)
}

/// Each end of the range is allowed, and a value between.
@Test(.timeLimit(.minutes(1)), arguments: [2, 5, 10] as [Int64])
func aClockRefusalThresholdInRangeIsTaken(refusals: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--clock-refusals-exclusion-threshold", "\(refusals)"])
  #expect(serve.clockRefusalsExclusionThreshold == refusals)
}

@Test(.timeLimit(.minutes(1))) func theClockRefusalThresholdIsInTheHelp() {
  #expect(Serve.helpMessage(columns: 400).contains("--clock-refusals-exclusion-threshold"))
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 1, 11, -1] as [Int64])
func aClockRefusalThresholdOutOfRangeIsRefused(refusals: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-refusals-exclusion-threshold=\(refusals)"])
  } throws: { error in
    Serve.message(for: error)
      == "clock_refusals_exclusion_threshold is \(refusals); it must be from 2 to 10"
  }
}

// MARK: - worker reports

@Test(.timeLimit(.minutes(1))) func withoutTheOptionsWorkerReportsGoStaleAtTheLostThresholdAndAreExported()
  throws
{
  let serve = try Serve.parse(stateDir)
  #expect(serve.nodeMetricsStaleAfterSeconds == JobQueue.defaultNodeMetricsStaleAfter)
  #expect(serve.metricsExportNodeReports == .on)
}

@Test(.timeLimit(.minutes(1)), arguments: [60, 180, 3_600] as [Int64])
func aStaleBoundInRangeIsTaken(seconds: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--node-metrics-stale-after-seconds", "\(seconds)"])
  #expect(serve.nodeMetricsStaleAfterSeconds == seconds)
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 59, 3_601, -1] as [Int64])
func aStaleBoundOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--node-metrics-stale-after-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error) == "node_metrics_stale_after_seconds is \(seconds); it must be from 60 to 3600"
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 8, 32] as [Int64])
func aClockOffsetWindowInRangeIsTaken(window: Int64) throws {
  #expect(try Serve.parse(stateDir).clockOffsetWindow == JobQueue.defaultClockOffsetWindow)
  #expect(try Serve.parse(stateDir + ["--clock-offset-window", "\(window)"]).clockOffsetWindow == window)
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 33, -1] as [Int64])
func aClockOffsetWindowOutOfRangeIsRefused(window: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-window=\(window)"])
  } throws: { error in
    Serve.message(for: error) == "clock_offset_window is \(window); it must be from 1 to 32"
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 5, 1_000] as [Int64])
func aClockOffsetRestartFloorInRangeIsTaken(floor: Int64) throws {
  #expect(try Serve.parse(stateDir).clockOffsetRestartFloorMilliseconds == 5)
  // A floor of 1 s with the drift over the window is more than the default warn limits, which a step could then
  // hide under, so they are raised with it.
  let warnLimits = [
    "--clock-offset-warn-milliseconds", "2000", "--clock-offset-vault-warn-milliseconds", "2000",
  ]
  let parsed = try Serve.parse(
    stateDir + ["--clock-offset-restart-floor-milliseconds", "\(floor)"] + warnLimits)
  #expect(parsed.clockOffsetRestartFloorMilliseconds == floor)
}

/// Each offset limit is taken as given, and refused outside its range, below the warn limit it pairs with, or
/// where a step of a node's clock could hide under the warn limits.
@Test(.timeLimit(.minutes(1))) func theClockOffsetLimitsAreTakenOrRefused() throws {
  let standard = try Serve.parse(stateDir).clockOffsetLimits
  #expect(standard == .defaults)
  #expect(standard.refusedSharePercent == 50)
  #expect(standard.refusedShareMinimumNodes == 3)
  let parsed = try Serve.parse(
    stateDir + [
      "--clock-offset-warn-milliseconds", "2000", "--clock-offset-refuse-milliseconds", "8000",
      "--clock-offset-samples", "5", "--clock-offset-vault-warn-milliseconds", "500",
      "--clock-offset-vault-refuse-milliseconds", "1500", "--clock-offset-refused-share-percent", "75",
      "--clock-offset-refused-share-min-nodes", "4",
    ]
  ).clockOffsetLimits
  #expect(parsed.warnMilliseconds == 2_000)
  #expect(parsed.refuseMilliseconds == 8_000)
  #expect(parsed.samples == 5)
  #expect(parsed.vaultWarnMilliseconds == 500)
  #expect(parsed.vaultRefuseMilliseconds == 1_500)
  #expect(parsed.refusedSharePercent == 75)
  #expect(parsed.refusedShareMinimumNodes == 4)
  let refusals: [([String], String)] = [
    (["--clock-offset-samples=0"], "clock_offset_samples is 0; it must be from 1 to 20"),
    (
      ["--clock-offset-warn-milliseconds=249"],
      "clock_offset_warn_milliseconds is 249; it must be from 250 to 30000"
    ),
    (
      ["--clock-offset-refuse-milliseconds=60001"],
      "clock_offset_refuse_milliseconds is 60001; it must be from 1000 to 60000"
    ),
    (
      ["--clock-offset-vault-warn-milliseconds=3000"],
      "clock_offset_vault_refuse_milliseconds is 2000; it must be at least clock_offset_vault_warn_milliseconds, 3000"
    ),
    (
      ["--clock-offset-refused-share-percent=9"],
      "clock_offset_refused_share_percent is 9; it must be from 10 to 99"
    ),
    (
      ["--clock-offset-refused-share-percent=100"],
      "clock_offset_refused_share_percent is 100; it must be from 10 to 99"
    ),
    (
      ["--clock-offset-refused-share-min-nodes=1"],
      "clock_offset_refused_share_min_nodes is 1; it must be from 2 to 1000"
    ),
    (
      ["--clock-offset-refused-share-min-nodes=1001"],
      "clock_offset_refused_share_min_nodes is 1001; it must be from 2 to 1000"
    ),
  ]
  for (arguments, message) in refusals {
    #expect {
      try Serve.parse(stateDir + arguments)
    } throws: { error in
      Serve.message(for: error) == message
    }
  }
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-restart-floor-milliseconds=1000"])
  } throws: { error in
    Serve.message(for: error).hasPrefix("a clock step of up to 1060000 microseconds can go unseen")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [30, 60, 3_600] as [Int64])
func anUnmeasuredTimeInRangeIsTaken(seconds: Int64) throws {
  #expect(try Serve.parse(stateDir).clockOffsetUnmeasuredAfterSeconds == 60)
  let parsed = try Serve.parse(stateDir + ["--clock-offset-unmeasured-after-seconds", "\(seconds)"])
  #expect(parsed.clockOffsetUnmeasuredAfterSeconds == seconds)
}

@Test(.timeLimit(.minutes(1)), arguments: [29, 3_601] as [Int64])
func anUnmeasuredTimeOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-unmeasured-after-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error)
      == "clock_offset_unmeasured_after_seconds is \(seconds); it must be from 30 to 3600"
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 1_001] as [Int64])
func aClockOffsetRestartFloorOutOfRangeIsRefused(floor: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-restart-floor-milliseconds=\(floor)"])
  } throws: { error in
    Serve.message(for: error)
      == "clock_offset_restart_floor_milliseconds is \(floor); it must be from 1 to 1000"
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [100, 500, 1_000] as [Int64])
func aClockOffsetRestartDriftInRangeIsTaken(drift: Int64) throws {
  #expect(try Serve.parse(stateDir).clockOffsetRestartDriftPpm == 500)
  let parsed = try Serve.parse(stateDir + ["--clock-offset-restart-drift-ppm", "\(drift)"])
  #expect(parsed.clockOffsetRestartDriftPpm == drift)
}

@Test(.timeLimit(.minutes(1)), arguments: [99, 1_001] as [Int64])
func aClockOffsetRestartDriftOutOfRangeIsRefused(drift: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-restart-drift-ppm=\(drift)"])
  } throws: { error in
    Serve.message(for: error) == "clock_offset_restart_drift_ppm is \(drift); it must be from 100 to 1000"
  }
}

/// The export is on or off, nothing else.
@Test(.timeLimit(.minutes(1))) func theExportOfWorkerReportsIsOnOrOff() throws {
  #expect(
    try Serve.parse(stateDir + ["--metrics-export-node-reports", "off"]).metricsExportNodeReports == .off)
  #expect(
    try Serve.parse(stateDir + ["--metrics-export-node-reports", "on"]).metricsExportNodeReports == .on)
  #expect(throws: (any Error).self) { try Serve.parse(stateDir + ["--metrics-export-node-reports", "no"]) }
  let help = Serve.helpMessage(columns: 400)
  #expect(help.contains("--node-metrics-stale-after-seconds"))
  #expect(help.contains("--metrics-export-node-reports"))
}

/// Sessions are always required, so the setting that turned them on is gone: given any value, as a coordinator set up
/// before would give it, the command is refused with what became of it, never run with the option ignored. The help
/// no longer shows it.
@Test(.timeLimit(.minutes(1)), arguments: ["on", "off", "yes"])
func theRemovedSessionsSettingIsRefusedWithWhatBecameOfIt(value: String) {
  let message =
    "--require-sessions was removed: sessions are always required, so leave it out; see docs/operations.md, "
    + "\"Going back to an older engine\""
  for arguments in [["--require-sessions", value], ["--require-sessions=\(value)"]] {
    #expect {
      try Serve.parse(stateDir + arguments)
    } throws: { error in
      Serve.message(for: error) == message
    }
  }
  #expect(!Serve.helpMessage(columns: 400).contains("require-sessions"))
}

/// A worker may hold a session for its claim beside one for its other requests, so one session per identity is
/// refused before anything starts, with the range.
@Test(.timeLimit(.minutes(1))) func oneSessionPerIdentityIsRefused() {
  #expect {
    try Serve.parse(stateDir + ["--sessions-per-identity", "1"])
  } throws: { error in
    Serve.message(for: error) == "sessions_per_identity is 1; it must be from 2 to 16"
  }
}

// MARK: - listener

/// `serve` listens on one IP address of this Mac, loopback by default; one beyond loopback is taken as well.
@Test(.timeLimit(.minutes(1))) func serveListensOnOneAddress() throws {
  #expect(try Serve.parse(stateDir).host == "127.0.0.1")
  for host in ["::1"] + [addressBeyondLoopback()].compactMap({ $0 }) {
    #expect(try Serve.parse(stateDir + ["--host", host]).host == host)
  }
}

/// Every host the listener refuses is refused before anything starts, with the listener's own reason.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "0.0.0.0", "::", "localhost", "coordinator.example", "224.0.0.1", "::ffff:192.168.1.10", "::1%lo0",
    "192.0.2.10", "fe80::1",
  ])
func serveRefusesAHostTheListenerRefuses(host: String) throws {
  let refusal = try #require(throws: CoordinatorServer.RefusedHost.self) {
    try CoordinatorServer.ListenerHost(host)
  }
  #expect {
    try Serve.parse(stateDir + ["--host", host])
  } throws: { error in
    Serve.message(for: error) == refusal.description
  }
}

// MARK: - sessions

@Test(.timeLimit(.minutes(1))) func withoutTheOptionsTheSessionSettingsAreTheDefaults() throws {
  #expect(try Serve.parse(stateDir).sessionSettings == SessionSettings())
  let defaults = SessionSettings()
  #expect(
    [
      defaults.pendingSeconds, defaults.idleSeconds, defaults.maximumAgeSeconds, defaults.perIdentity,
      defaults.total, defaults.pending, defaults.refusalAlertThreshold, defaults.refusalAlertWindowSeconds,
    ] == [30, 3_600, 43_200, 6, 256, 64, 20, 60])
}

/// Each session setting is an option of its name in dashes, taken at each end of its range.
@Test(.timeLimit(.minutes(1)), arguments: SessionSettings.settings)
func aSessionSettingInRangeIsTaken(setting: SessionSettings.Setting) throws {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Serve.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let serve = try Serve.parse(stateDir + [option, "\(value)"])
    #expect(serve.sessionSettings[keyPath: setting.keyPath] == value)
  }
}

/// A session setting outside its range refuses the command before anything is opened, naming the setting and its
/// range. The idle and age limits cannot be raised past the decided values.
@Test(.timeLimit(.minutes(1)), arguments: SessionSettings.settings)
func aSessionSettingOutOfRangeIsRefused(setting: SessionSettings.Setting) {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Serve.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Serve.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

// MARK: - listener addresses

@Test(.timeLimit(.minutes(1))) func theListenerAddressCheckIntervalIsTenSecondsUnlessGiven() throws {
  #expect(try Serve.parse(stateDir).listenerAddressCheckIntervalSeconds == 10)
  #expect(Serve.helpMessage(columns: 400).contains("--listener-address-check-interval-seconds"))
  for value: Int64 in [1, 300] {
    let serve = try Serve.parse(stateDir + ["--listener-address-check-interval-seconds", "\(value)"])
    #expect(serve.listenerAddressCheckIntervalSeconds == value)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 301] as [Int64])
func aListenerAddressCheckIntervalOutOfRangeIsRefused(value: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--listener-address-check-interval-seconds=\(value)"])
  } throws: { error in
    Serve.message(for: error)
      == "listener_address_check_interval_seconds is \(value); it must be from 1 to 300"
  }
}

// MARK: - connections

@Test(.timeLimit(.minutes(1))) func withoutTheOptionsTheConnectionSettingsAreTheDefaults() throws {
  #expect(try Serve.parse(stateDir).connectionSettings == ConnectionSettings())
  let defaults = ConnectionSettings()
  #expect(
    [
      defaults.maximum, defaults.perPeerMaximum, defaults.descriptorsReserved, defaults.requestReadSeconds,
      defaults.idleSeconds, defaults.writeStallSeconds, defaults.writeMinBytesPerSecond,
      defaults.writeWaitMaxSeconds,
    ] == [128, 16, 64, 10, 30, 30, 16_384, 300])
  let scrape = ScrapeSettings()
  #expect(scrape.connectionsMaximum == 8)
  #expect(
    [scrape.writeStallSeconds, scrape.writeMinBytesPerSecond, scrape.writeWaitMaxSeconds] == [
      30, 16_384, 300,
    ])
}

/// Each connection setting is an option of its name in dashes, taken at each end of its range.
@Test(.timeLimit(.minutes(1)), arguments: ConnectionSettings.settings)
func aConnectionSettingInRangeIsTaken(setting: ConnectionSettings.Setting) throws {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Serve.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let serve = try Serve.parse(stateDir + [option, "\(value)"])
    #expect(serve.connectionSettings[keyPath: setting.keyPath] == value)
  }
}

/// A connection setting outside its range refuses the command before anything is opened, naming the setting and its
/// range.
@Test(.timeLimit(.minutes(1)), arguments: ConnectionSettings.settings)
func aConnectionSettingOutOfRangeIsRefused(setting: ConnectionSettings.Setting) {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Serve.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Serve.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

@Test(.timeLimit(.minutes(1))) func theConnectionSettingsHaveTheirDecidedRanges() {
  #expect(
    ConnectionSettings.settings.map(\.name) == [
      "connections_max", "connections_per_peer_max", "descriptors_reserved", "request_read_seconds",
      "connection_idle_seconds", "write_stall_seconds", "write_min_bytes_per_second",
      "write_wait_max_seconds",
    ])
  #expect(
    ConnectionSettings.settings.map(\.range) == [
      16...4_096, 2...4_096, 32...1_024, 1...60, 1...60, 1...60, 2_048...1_048_576, 30...3_600,
    ])
  #expect(ScrapeSettings.connectionsLimit.name == "metrics_scrape_connections_max")
  #expect(ScrapeSettings.connectionsLimit.range == 2...64)
  #expect(
    ScrapeSettings.settings.suffix(3).map(\.name) == [
      "metrics_scrape_write_stall_seconds", "metrics_scrape_write_min_bytes_per_second",
      "metrics_scrape_write_wait_max_seconds",
    ])
  #expect(ScrapeSettings.settings.suffix(3).map(\.range) == [1...60, 2_048...1_048_576, 30...3_600])
}

/// `serve` holds the cap on how long answers may wait to a 4 MiB answer at the rate as configured, after the
/// allowance: at the defaults, 256 s and 30 s, within the 300 s cap. The scrape listener's settings are held alike.
@Test(.timeLimit(.minutes(1))) func theDefaultCapsHoldTheLargestAnswerAtTheRate() throws {
  try ConnectionSettings().checkWaitCap()
  try ScrapeSettings().checkWaitCap()
  var settings = ConnectionSettings()
  settings.writeStallSeconds = 45
  let refusal = try #require(throws: WaitCapTooShort.self) { try settings.checkWaitCap() }
  #expect(refusal.cap == .init(setting: "write_wait_max_seconds", value: 300))
  #expect(refusal.rate == .init(setting: "write_min_bytes_per_second", value: 16_384))
  #expect(refusal.allowance == .init(setting: "write_stall_seconds", value: 45))
  #expect(refusal.needed == 301)
  settings.writeWaitMaxSeconds = 301
  try settings.checkWaitCap()
  var scrape = ScrapeSettings()
  scrape.writeMinBytesPerSecond = 2_048
  let scrapeRefusal = try #require(throws: WaitCapTooShort.self) { try scrape.checkWaitCap() }
  #expect(scrapeRefusal.cap.setting == "metrics_scrape_write_wait_max_seconds")
  #expect(scrapeRefusal.rate.setting == "metrics_scrape_write_min_bytes_per_second")
  #expect(scrapeRefusal.allowance.setting == "metrics_scrape_write_stall_seconds")
  #expect(scrapeRefusal.needed == 30 + 2_048)
}

// MARK: - rate limits

@Test(.timeLimit(.minutes(1))) func withoutTheOptionsTheRateLimitSettingsAreTheDefaults() throws {
  #expect(try Serve.parse(stateDir).rateLimitSettings == RateLimitSettings())
}

/// Each rate limit setting is an option of its name in dashes, taken at each end of its range and refused, naming it
/// and its range, just outside it.
@Test(.timeLimit(.minutes(1)), arguments: RateLimitSettings.settings)
func aRateLimitSettingIsTakenInItsRangeAndRefusedOutsideIt(setting: RateLimitSettings.Setting) throws {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Serve.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let serve = try Serve.parse(stateDir + [option, "\(value)"])
    #expect(serve.rateLimitSettings[keyPath: setting.keyPath] == value)
  }
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Serve.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Serve.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

/// Without the options the clock guard runs on its defaults; each of its settings is an option of its name in
/// dashes, taken at each end of its range and refused, naming it and its range, just outside it.
@Test(.timeLimit(.minutes(1))) func withoutTheOptionsTheClockSettingsAreTheDefaults() throws {
  #expect(try Serve.parse(stateDir).clockGuard.settings == .defaults)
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
  #expect(Serve.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let parsed = try Serve.parse(stateDir + [option, "\(value)"])
    #expect(parsed.clockGuard.settings[keyPath: setting.keyPath] == value)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ClockGuardSettings.settings)
func aClockSettingOutOfRangeIsRefused(setting: ClockGuardSettings.Setting) {
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Serve.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Serve.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

// MARK: - metrics scrape

@Test(.timeLimit(.minutes(1))) func withoutTheOptionThereIsNoScrapeListener() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.metricsListen == nil)
  #expect(serve.scrapeSettings == ScrapeSettings())
  #expect(Serve.helpMessage(columns: 400).contains("--metrics-listen"))
}

@Test(.timeLimit(.minutes(1))) func theScrapeListenerTakesALoopbackAddress() throws {
  let serve = try Serve.parse(stateDir + ["--metrics-listen", "127.0.0.1:9464"])
  #expect(serve.metricsListen == (try ScrapeAddress(parsing: "127.0.0.1:9464")))
  let six = try Serve.parse(stateDir + ["--metrics-listen", "[::1]:9464"])
  #expect(six.metricsListen?.host == "::1")
}

/// The address is parsed once, as the option is read: an address the listener cannot take refuses the command
/// before anything is opened, so no later step finds it unparsed and goes without the listener.
private func refusedListenAddress(_ address: String, because reason: String) -> String {
  "The value '\(address)' is invalid for '--metrics-listen <address:port>': \(reason)"
}

/// An address off loopback refuses the command before anything is opened.
@Test(
  .timeLimit(.minutes(1)), arguments: ["0.0.0.0:9464", "192.168.1.10:9464", "localhost:9464", "[::]:9464"])
func aScrapeListenerOffLoopbackIsRefused(address: String) {
  #expect {
    try Serve.parse(stateDir + ["--metrics-listen", address])
  } throws: { error in
    Serve.message(for: error)
      == refusedListenAddress(
        address,
        because: "the scrape listener listens on a literal loopback address only, in 127.0.0.0/8 or ::1")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["127.0.0.1", "127.0.0.1:0", "127.0.0.1:65536"])
func aScrapeAddressNotInTheFormIsRefused(address: String) throws {
  let refusal = try #require(throws: ScrapeAddress.Refusal.self) { try ScrapeAddress(parsing: address) }
  #expect {
    try Serve.parse(stateDir + ["--metrics-listen", address])
  } throws: { error in
    Serve.message(for: error) == refusedListenAddress(address, because: refusal.reason)
  }
}

/// The scrape listener cannot take the control API's own socket: refused before anything starts, rather than one
/// of the two listeners losing a race for the port.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([] as [String], "127.0.0.1:23732", "127.0.0.1", 23732),
    (["--port", "23800"], "127.0.0.1:23800", "127.0.0.1", 23800),
    (["--host", "::1"], "[::1]:23732", "::1", 23732),
  ])
func aScrapeListenerOnTheAPIsOwnSocketIsRefused(
  options: [String], address: String, host: String, port: Int
) {
  #expect {
    try Serve.parse(stateDir + options + ["--metrics-listen", address])
  } throws: { error in
    Serve.message(for: error)
      == "--metrics-listen is \(address), the control API's own address and port (--host \(host), --port \(port)); "
      + "give the scrape listener a port of its own"
  }
}

@Test(.timeLimit(.minutes(1))) func aScrapeListenerBesideTheAPIIsTaken() throws {
  for arguments in [
    ["--metrics-listen", "127.0.0.1:23733"], ["--host", "::1", "--metrics-listen", "127.0.0.1:23732"],
    ["--metrics-listen", "[::1]:23732"],
  ] {
    #expect(try Serve.parse(stateDir + arguments).metricsListen != nil, "\(arguments)")
  }
}

/// Each scrape setting is an option of its name in dashes, taken at each end of its range.
@Test(.timeLimit(.minutes(1)), arguments: ScrapeSettings.settings.map(\.name))
func aScrapeSettingInRangeIsTaken(name: String) throws {
  let setting = try #require(ScrapeSettings.settings.first { $0.name == name })
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  #expect(Serve.helpMessage(columns: 400).contains(option))
  for value in [setting.range.lowerBound, setting.range.upperBound] {
    let serve = try Serve.parse(stateDir + [option, "\(value)"])
    #expect(serve.scrapeSettings[keyPath: setting.keyPath] == value)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ScrapeSettings.settings.map(\.name))
func aScrapeSettingOutOfRangeIsRefused(name: String) throws {
  let setting = try #require(ScrapeSettings.settings.first { $0.name == name })
  let option = "--\(setting.name.replacingOccurrences(of: "_", with: "-"))"
  for value in [setting.range.lowerBound - 1, setting.range.upperBound + 1] {
    #expect {
      try Serve.parse(stateDir + ["\(option)=\(value)"])
    } throws: { error in
      Serve.message(for: error)
        == "\(setting.name) is \(value); it must be from \(setting.range.lowerBound) to \(setting.range.upperBound)"
    }
  }
}

/// The clock options given reach the guard the command starts with, not only the parsed options.
@Test(.timeLimit(.minutes(1))) func theClockSettingsGivenReachTheGuard() throws {
  let parsed = try Serve.parse(
    stateDir + [
      "--clock-backwards-limit-seconds", "10", "--clock-step-settle-seconds", "600",
      "--clock-drift-drain-ppm", "250", "--clock-read-spread-milliseconds", "20",
    ])
  var expected = ClockGuardSettings()
  expected.backwardsLimitSeconds = 10
  expected.stepSettleSeconds = 600
  expected.driftDrainPPM = 250
  expected.readSpreadMilliseconds = 20
  let clockGuard = try parsed.clocks.clockGuard(on: try inMemoryCoordinatorDatabase())
  #expect(clockGuard.settings == expected)
  #expect(
    try Serve.parse(stateDir).clocks.clockGuard(on: try inMemoryCoordinatorDatabase()).settings == .defaults)
}

// MARK: - clock offset, development only

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheClockHasNoOffsetAndTheOptionIsHidden() throws {
  #expect(try Serve.parse(stateDir).clockGuard.systemClockOffsetSeconds == 0)
  // The clock offset's other settings are not hidden; this one, and its help, are.
  let help = Serve.helpMessage(columns: 400)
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
  let parsed = try Serve.parse(["--state-dir", directory.path, "--clock-offset-seconds", "\(offset)"])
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
    Int64.max,
  ])
func aClockOffsetOutOfRangeIsRefused(offset: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--clock-offset-seconds=\(offset)"])
  } throws: { error in
    Serve.message(for: error) == "clock_offset_seconds is \(offset); it must be from -315360000 to 315360000"
  }
}

@Test(.timeLimit(.minutes(1))) func aClockOffsetIsTakenUnderADevelopmentFleetAndLogged() throws {
  let directory = try TemporaryDirectory()
  try Fleet(trust: .development).writeTrustFile(in: directory.path)
  let parsed = try Serve.parse(["--state-dir", directory.path, "--clock-offset-seconds", "3600"])
  _ = try parsed.clocks
  let log = CapturedLog()
  parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
  let changed = log.entries("coordinator_setting_changed")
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
  let parsed = try Serve.parse(["--state-dir", directory.path, "--clock-offset-seconds", "-3600"])
  #expect {
    try parsed.clocks
  } throws: { error in
    Serve.message(for: error).contains("for development fleets only")
  }
}

/// Refused before anything is opened: the state directory is left as it was, with no database or token made.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.production, nil])
func aStartAtAClockOffsetUnderAnyOtherTrustCreatesNoState(trust: Fleet.Trust?) async throws {
  let directory = try TemporaryDirectory()
  if let trust { try Fleet(trust: trust).writeTrustFile(in: directory.path) }
  let before = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  let parsed = try Serve.parse(
    [
      "--state-dir", directory.path, "--clock-offset-seconds", "5", "--port", "0", "--metrics-listen",
      "127.0.0.1:1",
    ])
  await #expect {
    try await parsed.run()
  } throws: { error in
    Serve.message(for: error).contains("for development fleets only")
  }
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == before)
}

@Test(.timeLimit(.minutes(1))) func noClockOffsetIsNeitherCheckedNorLogged() throws {
  let directory = try TemporaryDirectory()
  let parsed = try Serve.parse(["--state-dir", directory.path])
  _ = try parsed.clocks
  let log = CapturedLog()
  parsed.clockGuard.warnOfSystemClockOffset(logger: log.logger)
  #expect(log.all.isEmpty)
}

// MARK: - enroll

@Test(.timeLimit(.minutes(1))) func enrollIsASubcommand() {
  #expect(CoordinatorCommand.configuration.subcommands.contains { $0 == Enroll.self })
}

/// A hardware key and a remote confirmation unless each is asked for otherwise, explicitly; never inferred.
@Test(.timeLimit(.minutes(1))) func enrollDefaultsToAHardwareKeyAndARemoteConfirmation() throws {
  let base = stateDir + ["--bundle", "-", "--node-id", "coordinator-1"]
  let plain = try Enroll.parse(base)
  #expect(!plain.softwareKey)
  #expect(!plain.confirmedAtConsole)
  #expect(plain.waitSeconds == 120)
  let chosen = try Enroll.parse(base + ["--software-key", "--confirmed-at-console"])
  #expect(chosen.softwareKey)
  #expect(chosen.confirmedAtConsole)
}

@Test(.timeLimit(.minutes(1))) func enrollRefusesARelativeStateDirectoryOrANodeIDThatIsNotARosterName() {
  #expect(throws: (any Error).self) {
    try Enroll.parse(stateDir + ["--bundle", "-", "--node-id", "coordinator 1"])
  }
  #expect(throws: (any Error).self) {
    try Enroll.parse(["--state-dir", "coordinator", "--bundle", "-", "--node-id", "coordinator-1"])
  }
  #expect(throws: (any Error).self) {
    try Enroll.parse(stateDir + ["--bundle", "-", "--node-id", "c", "--wait-seconds", "0"])
  }
}

/// The handoff carries the bundle without surrounding space, the id, and the key storage and confirmation asked for;
/// a line that is not a bundle is refused before anything is written.
@Test(.timeLimit(.minutes(1))) func enrollHandsOverWhatItWasGiven() throws {
  let enroll = try Enroll.parse(stateDir + ["--bundle", "-", "--node-id", "coordinator-1", "--software-key"])
  #expect(throws: ValidationError.self) { try enroll.handoff(from: "not a bundle") }
  let bundle = try EnrollmentScene(fleet: try Fleet()).issue(EnrollmentScene.coordinatorGrant()).bundle
  #expect(
    try enroll.handoff(from: "  \(bundle.line)\n")
      == EnrollmentHandoff(
        bundle: bundle.line, nodeID: "coordinator-1", keyStorage: .software, confirmedAtConsole: false))
}

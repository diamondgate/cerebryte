import CerebryteDeviceEnrollment
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

// `run` parses its settings, and the command tests check the values parsed. These run the built
// `cerebryte-worker run` as a real process, with every setting of one group away from its default, and read the
// settings back from what the engine logs from the values it was given: `worker_setting_changed`, and
// `worker_started` for the coordinator's address and the system reserve. A `run()` that dropped one, leaving it at
// its default, fails its group's test.
//
// Not covered: the development-only `--clock-offset-seconds`, whose line the command logs itself, before it hands
// the offset over, so it would prove nothing.

/// Where every worker here sends its requests: nothing answers there, and the engine logs every setting before its
/// first request.
private let unanswered = "http://127.0.0.1:1"

/// A fresh state directory holding what enrollment leaves, a development fleet's trust file and a pinned node key,
/// in a directory that also takes `run`'s output.
private func runStateDirectory() throws -> (directory: TemporaryDirectory, state: String) {
  let directory = try TemporaryDirectory()
  let state = directory.file("state")
  guard mkdir(state, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
  try Fleet().writeTrustFile(in: state)
  try pinNode(in: state, at: Int64(Date().timeIntervalSince1970))
  return (directory, state)
}

/// `run` on `worker`'s state directory, by default a fresh one, with `arguments`, under `descriptorLimit` if one is
/// given.
private func launchRun(
  _ arguments: [String], in worker: (directory: TemporaryDirectory, state: String)? = nil,
  descriptorLimit: Int64? = nil
) throws -> LaunchedExecutable {
  let worker = try worker ?? runStateDirectory()
  return try LaunchedExecutable(
    "cerebryte-worker",
    arguments: ["run", "--state-dir", worker.state, "--coordinator", unanswered] + arguments,
    outputIn: worker.directory, keeping: worker.directory, descriptorLimit: descriptorLimit)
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

/// The lines `run` logged up to its first request, which failed: the engine logs every setting before it.
private func linesToTheFirstRequest(of process: LaunchedExecutable) async throws -> [LogLine] {
  try await process.lines { $0.contains { $0.message == "coordinator_request_failed" } }
}

private func expectRunHandsOver(_ settings: [(name: String, value: String)]) async throws {
  let (arguments, changed) = options(settings)
  let process = try launchRun(arguments)
  #expect(try await linesToTheFirstRequest(of: process).changedSettings("worker_setting_changed") == changed)
}

@Test(.timeLimit(.minutes(1))) func runHandsItsClockGuardSettingsToTheGuard() async throws {
  try await expectRunHandsOver([
    ("clock-backwards-limit-seconds", "7"), ("clock-step-settle-seconds", "31"),
    ("clock-drift-drain-ppm", "501"), ("clock-read-spread-milliseconds", "11"),
  ])
}

@Test(.timeLimit(.minutes(1))) func runHandsItsAlertThresholdsToTheEngine() async throws {
  try await expectRunHandsOver([
    ("coordinator-unreachable-after-seconds", "61"), ("fenced-attempts-count", "4"),
    ("fenced-attempts-window-seconds", "3601"), ("cancel-refused-alert-interval-seconds", "3601"),
    ("prekey-unpublished-after-seconds", "901"), ("prekey-churn-alert-interval-seconds", "901"),
  ])
}

@Test(.timeLimit(.minutes(1))) func runHandsItsLimitsToTheEngine() async throws {
  try await expectRunHandsOver([
    ("answered-result-retention-seconds", "86401"), ("retry-after-ceiling-seconds", "301"),
    ("claim-wait-minimum-seconds", "2"), ("claim-wait-maximum-seconds", "26"),
    ("clock-skew-backoff-floor-seconds", "61"), ("clock-skew-backoff-cap-seconds", "901"),
    ("unknown-prekey-replacement-interval-seconds", "901"), ("metrics-report-interval-seconds", "61"),
    ("stale-roster-session-maximum-age-seconds", "43199"), ("session-reopen-margin-seconds", "31"),
    ("session-close-retries", "3"),
    ("clock-offset-window", "9"), ("clock-offset-restart-floor-milliseconds", "6"),
    ("clock-offset-restart-drift-ppm", "501"), ("clock-offset-refuse-milliseconds", "5001"),
  ])
}

/// `run` with a scrape listener that could outgrow its descriptor limit does not start, and changes nothing in its
/// state directory: the check comes before the token file is made and the databases are opened. The listener's
/// address is never bound.
@Test(.timeLimit(.minutes(1))) func aRunRefusedForItsDescriptorLimitLeavesItsStateDirectoryAsItWas()
  async throws
{
  let worker = try runStateDirectory()
  let before = try contents(ofDirectory: worker.state)
  let process = try launchRun(
    ["--metrics-listen", "127.0.0.1:2", "--metrics-scrape-connections-max", "64"], in: worker,
    descriptorLimit: 130)
  let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
    try await process.lines { _ in false }
  }
  #expect(ended.status != 0)
  #expect(ended.output.contains("this process may open 130 (RLIMIT_NOFILE)"))
  #expect(try contents(ofDirectory: worker.state) == before)
}

/// `run` with a scrape listener whose cap on how long answers may wait a 4 MiB answer at its rate, after its
/// allowance, would outlast does not start, says why, and changes nothing in its state directory: the check comes
/// before the token file is made and the databases are opened.
@Test(.timeLimit(.minutes(1))) func aRunRefusedForItsScrapeListenersCapLeavesItsStateDirectoryAsItWas()
  async throws
{
  let worker = try runStateDirectory()
  let before = try contents(ofDirectory: worker.state)
  let process = try launchRun(
    ["--metrics-listen", "127.0.0.1:2", "--metrics-scrape-write-wait-max-seconds", "285"], in: worker)
  let ended = try await #require(throws: LaunchedExecutable.Ended.self) {
    try await process.lines { _ in false }
  }
  #expect(ended.status != 0)
  #expect(
    ended.output.contains(
      "metrics_scrape_write_wait_max_seconds is 285, shorter than a 4 MiB answer takes at "
        + "metrics_scrape_write_min_bytes_per_second 16384 after metrics_scrape_write_stall_seconds 30"),
    "\(ended.output)")
  #expect(try contents(ofDirectory: worker.state) == before)
}

@Test(.timeLimit(.minutes(1))) func runHandsItsMetricsListenerAndItsSettingsToTheScrapeListener() async throws
{
  let (arguments, changed) = options([
    ("metrics-scrape-cache-seconds", "2"), ("metrics-scrape-refusal-log-window-seconds", "61"),
    ("metrics-scrape-connections-max", "9"), ("metrics-scrape-write-stall-seconds", "31"),
    ("metrics-scrape-write-min-bytes-per-second", "16385"), ("metrics-scrape-write-wait-max-seconds", "301"),
  ])
  let (process, _) = try await launchListening(on: "127.0.0.1") { port in
    try launchRun(["--metrics-listen", "127.0.0.1:\(port)"] + arguments)
  }
  #expect(try await linesToTheFirstRequest(of: process).changedSettings("worker_setting_changed") == changed)
}

@Test(.timeLimit(.minutes(1))) func runHandsTheCoordinatorAndTheSystemReserveToTheEngine() async throws {
  let reserve: Int64 = 1_073_741_824 + 4_096
  let process = try launchRun(["--system-reserve-bytes", "\(reserve)"])
  let started = try await linesToTheFirstRequest(of: process).filter { $0.message == "worker_started" }
  #expect(started.map { $0.metadata["coordinator"] } == [unanswered])
  #expect(started.map { $0.metadata["system_reserve_bytes"] } == ["\(reserve)"])
  #expect(unanswered != CoordinatorAddress.standard)
}

/// A port found free but taken before `run` binds it is the expected race: the worker stops, and the next port is
/// tried.
@Test(.timeLimit(.minutes(1))) func aMetricsPortTakenBeforeRunBindsItIsRetriedOnAnother() async throws {
  let held = try HeldLoopbackPort(on: "127.0.0.1")
  var offered = [held.port]
  let (process, port) = try await launchListening(
    on: "127.0.0.1",
    ports: { offered.isEmpty ? try freeLoopbackPort(on: "127.0.0.1") : offered.removeFirst() }
  ) { port in try launchRun(["--metrics-listen", "127.0.0.1:\(port)"]) }
  #expect(port != held.port)
  #expect(process.lines.listens(on: "127.0.0.1:\(port)"))
}

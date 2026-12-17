import ArgumentParser
import CerebryteWorker
import Testing

@testable import cerebryte_worker

/// Every safety limit and alert threshold has an option named as it is logged, and each reaches the settings the
/// worker runs with.
@Test(.timeLimit(.minutes(1))) func everySettingHasAnOptionThatReachesTheWorker() throws {
  let run = try Run.parse([
    "--state-dir", "/private/tmp/worker", "--coordinator", "http://127.0.0.1:24000",
    "--system-reserve-bytes", "8589934592",
    "--coordinator-unreachable-after-seconds", "90", "--fenced-attempts-count", "5",
    "--fenced-attempts-window-seconds", "7200", "--cancel-refused-alert-interval-seconds", "600",
    "--answered-result-retention-seconds", "7200", "--retry-after-ceiling-seconds", "60",
    "--claim-wait-minimum-seconds", "2", "--claim-wait-maximum-seconds", "30",
    "--clock-skew-backoff-floor-seconds", "20", "--clock-skew-backoff-cap-seconds", "120",
  ])
  #expect(run.state.stateDir == "/private/tmp/worker")
  #expect(try run.coordinatorAddress == CoordinatorAddress("http://127.0.0.1:24000"))
  #expect(run.systemReserveBytes == 8 << 30)
  #expect(
    try run.alertThresholds
      == WorkerAlertThresholds(
        coordinatorUnreachableAfterSeconds: 90, fencedAttemptsCount: 5, fencedAttemptsWindowSeconds: 7200,
        cancelRefusedAlertIntervalSeconds: 600))
  #expect(
    try run.limits
      == WorkerLimits(
        answeredResultRetentionSeconds: 7200, retryAfterCeilingSeconds: 60, claimWaitMinimumSeconds: 2,
        claimWaitMaximumSeconds: 30, clockSkewBackoffFloorSeconds: 20, clockSkewBackoffCapSeconds: 120))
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
      ["--claim-wait-maximum-seconds", "121"], "claim_wait_maximum_seconds is 121; it must be from 10 to 120"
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
  #expect(throws: (any Error).self) { try Initialize.parse(["--state-dir", "worker", "--node-id", "mac-1"]) }
}

@Test(.timeLimit(.minutes(1))) func initialisingNamesTheStateDirectoryAndNodeID() throws {
  let initialize = try Initialize.parse(["--state-dir", "/private/tmp/worker", "--node-id", "mac-1"])
  #expect(initialize.state.stateDir == "/private/tmp/worker")
  #expect(initialize.nodeID == "mac-1")
}

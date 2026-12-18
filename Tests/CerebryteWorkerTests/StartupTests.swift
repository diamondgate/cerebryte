import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

private let gib: Int64 = 1 << 30

/// `init` creates the node key in the state directory and pins the node id with it; running it again with the
/// same id gives the same key, and with another id is refused.
@Test(.timeLimit(.minutes(1))) func initialisingAWorkerPinsItsIDWithANewKey() throws {
  let directory = try TemporaryDirectory()
  let identity = try WorkerStartup.initialize(
    stateDirectory: directory.path, nodeID: Fleet.mac, at: Fleet.start)
  #expect(identity.nodeID == Fleet.mac)
  #expect(try directory.mode(of: NodeKeyFile.path(in: directory.path)) == 0o600)
  let again = try WorkerStartup.initialize(stateDirectory: directory.path, nodeID: Fleet.mac, at: Fleet.start)
  #expect(again.publicKey.rawRepresentation == identity.publicKey.rawRepresentation)
  #expect(throws: WorkerStartupError.identity(.pinnedToAnotherNode(Fleet.mac))) {
    try WorkerStartup.initialize(stateDirectory: directory.path, nodeID: Fleet.otherMac, at: Fleet.start)
  }
}

/// A worker state directory `init` set up, with the fleet's trust file.
private struct WorkerState {
  let directory: TemporaryDirectory
  let fleet: Fleet
  let coordinator: CoordinatorAddress
  let log = CapturedLog()

  init(trust: Bool = true, initialised: Bool = true) throws {
    directory = try TemporaryDirectory()
    fleet = try Fleet()
    coordinator = try CoordinatorAddress(CoordinatorAddress.standard)
    if initialised {
      _ = try WorkerStartup.initialize(stateDirectory: directory.path, nodeID: Fleet.mac, at: Fleet.start)
    }
    if trust { try fleet.writeTrustFile(in: directory.path) }
  }

  func open(
    physicalMemoryBytes: Int64 = 64 * gib, systemReserveBytes: Int64? = nil
  ) async throws(WorkerStartupError) -> WorkerEngine {
    try await WorkerStartup.open(
      stateDirectory: directory.path, coordinator: coordinator,
      systemReserveBytes: systemReserveBytes, alertThresholds: .standard, limits: .standard,
      detector: FixedCapacityDetector(
        physicalMemoryBytes: physicalMemoryBytes, processorCount: 12, hasGPU: true),
      memory: FakeMemoryWatch(), wallClock: fleet.clock, clock: ManualSleepClock(), logger: log.logger)
  }
}

/// `run` starts from what `init` and the trust file left, reports its capacity net of the system reserve, and
/// logs what it started with.
@Test(.timeLimit(.minutes(1))) func aWorkerStartsWithItsCapacityNetOfTheReserve() async throws {
  let state = try WorkerState()
  let engine = try await state.open()
  #expect(
    await engine.environment.capacity
      == Capacity(memoryBytes: 64 * gib - 5_884_105_195, cpuMillis: 12_000, gpus: 1, macosVMSlots: 0))
  #expect(await engine.environment.identity.nodeID == Fleet.mac)
  let started = try #require(state.log.entries("worker_started").first)
  #expect(started.level == .info)
  #expect(
    started.metadata == [
      "node_id": "mac-1", "coordinator": "http://127.0.0.1:23732", "roster_version": "none",
      "physical_memory_bytes": "\(64 * gib)", "system_reserve_bytes": "5884105195",
      "memory_bytes": "\(64 * gib - 5_884_105_195)", "cpu_millis": "12000", "gpus": "1",
    ])
}

/// `--system-reserve-bytes` replaces the computed reserve.
@Test(.timeLimit(.minutes(1))) func aReserveGivenReplacesTheComputedOne() async throws {
  let state = try WorkerState()
  let engine = try await state.open(systemReserveBytes: 60 * gib)
  #expect(await engine.environment.capacity.memoryBytes == 4 * gib)
  #expect(state.log.entries("worker_started").first?.metadata["system_reserve_bytes"] == "\(60 * gib)")
}

@Test(.timeLimit(.minutes(1))) func aWorkerDoesNotStartWithoutWhatInitAndTheTrustFileLeave() async throws {
  let untrusted = try WorkerState(trust: false)
  await #expect {
    try await untrusted.open()
  } throws: { error in
    guard case .trust(.missing) = error as? WorkerStartupError else { return false }
    return true
  }
  await #expect(throws: WorkerStartupError.identity(.notInitialised)) {
    try await WorkerState(initialised: false).open()
  }
  let small = try WorkerState()
  await #expect(
    throws: WorkerStartupError.capacity(.reserveNotBelowPhysicalMemory(reserve: 4 * gib, physical: 4 * gib))
  ) { try await small.open(physicalMemoryBytes: 4 * gib) }
  #expect(small.log.entries("worker_started").isEmpty)
}

/// A stored roster chain that no longer verifies under the trust file stops the start, naming the version.
@Test(.timeLimit(.minutes(1))) func aStoredRosterThatNoLongerVerifiesStopsTheStart() async throws {
  let state = try WorkerState(trust: false)
  do {
    let database = try StateDatabase.open(WorkerDatabase.kind, in: state.directory.path, at: Fleet.start)
    let setup = try EngineSetup(state.fleet, database: database)
    _ = try await setup.readyEngine()
  }
  // Another development key under the same fleet id.
  try Fleet(keys: .fresh).writeTrustFile(in: state.directory.path)
  await #expect {
    try await state.open()
  } throws: { error in
    guard case .rosterLoad(let failure) = error as? WorkerStartupError else { return false }
    return failure.version == 1
  }
  let failed = try #require(state.log.entries("roster_load_failed").first)
  #expect(failed.level == .error)
  #expect(failed.metadata["version"] == "1")
  #expect(failed.metadata["reason"] != nil)
}

/// Each alert is logged as a warning whose message is its token, marked as an alert, with its details.
@Test(.timeLimit(.minutes(1))) func alertsAreLoggedAsWarningsWithTheirTokens() {
  let log = CapturedLog()
  let raise = WorkerStartup.alertLogger(log.logger)
  let alerts: [(WorkerAlert, String, [String: String])] = [
    (
      .rosterRefused(reason: "chain_broken", claimedVersion: 4), "roster_refused",
      ["reason": "chain_broken", "source": "heartbeat", "claimed_version": "4"]
    ),
    (
      .rosterCheckpointRefused(reason: "expired", source: .load), "roster_checkpoint_refused",
      ["reason": "expired", "source": "load"]
    ),
    (
      .rosterForkDetected(version: 3, held: "aa", published: "bb"), "roster_fork_detected",
      ["version": "3", "held_hash": "aa", "published_hash": "bb"]
    ),
    (
      .rosterStale(ageSeconds: nil, boundSeconds: 900), "roster_stale",
      ["age_seconds": "none", "bound_seconds": "900"]
    ),
    (.identityKeyMismatch(rosterVersion: 2), "identity_key_mismatch", ["roster_version": "2"]),
    (
      .cancelRefused(jobID: "j", attempt: 1, reason: "not_own"), "cancel_refused",
      ["job_id": "j", "attempt": "1", "reason": "not_own"]
    ),
    (
      .resultDeliveryUnconfirmed(jobID: "j", attempt: 2, reason: "stale_attempt"),
      "result_delivery_unconfirmed",
      ["job_id": "j", "attempt": "2", "reason": "stale_attempt"]
    ),
    (.coordinatorUnreachable(unansweredSeconds: 61), "coordinator_unreachable", ["unanswered_seconds": "61"]),
    (
      .attemptsFencedRepeatedly(count: 3, windowSeconds: 3600), "attempts_fenced_repeatedly",
      ["count": "3", "window_seconds": "3600"]
    ),
    (.clockSkewSuspected(reason: "expired"), "clock_skew_suspected", ["reason": "expired"]),
  ]
  for (alert, _, _) in alerts { raise(alert) }
  #expect(log.all.map(\.level) == Array(repeating: .warning, count: alerts.count))
  #expect(log.messages == alerts.map(\.1))
  for (entry, (_, _, details)) in zip(log.all, alerts) {
    var expected = details
    expected["alert"] = "true"
    #expect(entry.metadata.mapValues { "\($0)" } == expected)
  }
}

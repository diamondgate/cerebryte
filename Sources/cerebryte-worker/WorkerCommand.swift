import ArgumentParser
import CerebryteCore
import CerebryteProtocol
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
    subcommands: [Initialize.self, Run.self]
  )
}

/// The state directory option every subcommand takes.
struct StateDirectoryOption: ParsableArguments {
  @Option(
    help: """
      Directory holding the worker's node key (node-key), its database (worker.sqlite) and its fleet trust \
      (fleet-trust.json). Must exist, be owned by this user with no group or other permissions, and have no \
      symbolic links in its path.
      """)
  var stateDir: String

  func validate() throws {
    // The working directory of a service is not something to rely on.
    guard stateDir.hasPrefix("/") else { throw ValidationError("--state-dir must be an absolute path.") }
  }
}

struct Initialize: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "init",
    abstract: "Create the node key and pin the node id; prints the public key to list in the roster.",
    discussion: """
      Running it again with the same node id changes nothing and prints the same key. A state directory is \
      never moved to another node id.
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(name: .customLong("node-id"), help: "The node's id in the roster.")
  var nodeID: String

  func run() throws {
    let identity = try WorkerStartup.initialize(
      stateDirectory: state.stateDir, nodeID: nodeID, at: wholeSeconds(SystemWallClock().now()))
    print(
      """
      Node \(identity.nodeID) is initialised in \(state.stateDir).
      Public key: \(identity.publicKey.rawRepresentation.base64EncodedString())
      """)
  }
}

struct Run: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Heartbeat, claim and run jobs until stopped with SIGINT or SIGTERM.",
    discussion: """
      The state directory must hold what `init` created and the fleet trust file. Each limit and alert \
      threshold below is refused outside its range, and one set to other than its default is logged as \
      worker_setting_changed at start (docs/operations.md).
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "The coordinator's address: plain HTTP to a loopback address of this host.")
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

  @Option(help: "Keep a result in the outbox this long once the coordinator has answered it.")
  var answeredResultRetentionSeconds = WorkerLimits.standard.answeredResultRetentionSeconds

  @Option(help: "The longest Retry-After honoured.")
  var retryAfterCeilingSeconds = WorkerLimits.standard.retryAfterCeilingSeconds

  @Option(help: "The least of the coordinator's maximum claim wait the worker takes.")
  var claimWaitMinimumSeconds = WorkerLimits.standard.claimWaitMinimumSeconds

  @Option(help: "The most of the coordinator's maximum claim wait the worker takes.")
  var claimWaitMaximumSeconds = WorkerLimits.standard.claimWaitMaximumSeconds

  @Option(help: "The first wait after a refusal for a request's time window.")
  var clockSkewBackoffFloorSeconds = WorkerLimits.standard.clockSkewBackoffFloorSeconds

  @Option(help: "The longest wait after refusals for a request's time window.")
  var clockSkewBackoffCapSeconds = WorkerLimits.standard.clockSkewBackoffCapSeconds

  var coordinatorAddress: CoordinatorAddress {
    get throws { try CoordinatorAddress(coordinator) }
  }

  var alertThresholds: WorkerAlertThresholds {
    get throws {
      try WorkerAlertThresholds(
        coordinatorUnreachableAfterSeconds: coordinatorUnreachableAfterSeconds,
        fencedAttemptsCount: fencedAttemptsCount, fencedAttemptsWindowSeconds: fencedAttemptsWindowSeconds,
        cancelRefusedAlertIntervalSeconds: cancelRefusedAlertIntervalSeconds)
    }
  }

  var limits: WorkerLimits {
    get throws {
      try WorkerLimits(
        answeredResultRetentionSeconds: answeredResultRetentionSeconds,
        retryAfterCeilingSeconds: retryAfterCeilingSeconds, claimWaitMinimumSeconds: claimWaitMinimumSeconds,
        claimWaitMaximumSeconds: claimWaitMaximumSeconds,
        clockSkewBackoffFloorSeconds: clockSkewBackoffFloorSeconds,
        clockSkewBackoffCapSeconds: clockSkewBackoffCapSeconds)
    }
  }

  func validate() throws {
    if let systemReserveBytes, systemReserveBytes < 0 {
      throw ValidationError("--system-reserve-bytes must not be negative.")
    }
    do {
      _ = try coordinatorAddress
      _ = try alertThresholds
      _ = try limits
    } catch {
      throw ValidationError("\(error)")
    }
  }

  func run() async throws {
    let logger = Logger(label: "cerebryte-worker")
    let engine = try await WorkerStartup.open(
      stateDirectory: state.stateDir, coordinator: try coordinatorAddress,
      systemReserveBytes: systemReserveBytes,
      alertThresholds: try alertThresholds, limits: try limits, detector: SystemCapacityDetector(),
      memory: SystemMemoryWatch(), wallClock: SystemWallClock(), clock: ContinuousClock(), logger: logger)
    let running = Task { try await engine.run() }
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

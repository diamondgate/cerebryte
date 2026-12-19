import ArgumentParser
import CerebryteCoordinator
import CerebryteCore
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import Hummingbird

@main
struct CoordinatorCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-coordinator",
    abstract: "Run the Cerebryte coordinator (queue and scheduling).",
    version: CerebryteVersion.current,
    subcommands: [Serve.self, RestoreSnapshot.self],
    defaultSubcommand: Serve.self
  )
}

/// The state directory option every subcommand takes.
struct StateDirectoryOption: ParsableArguments {
  @Option(
    help: """
      Directory holding the coordinator's database (coordinator.sqlite) and its snapshots. Must exist, be \
      owned by this user with no group or other permissions, and have no symbolic links in its path.
      """)
  var stateDir: String

  func validate() throws {
    // The working directory of a service is not something to rely on.
    guard stateDir.hasPrefix("/") else { throw ValidationError("--state-dir must be an absolute path.") }
  }
}

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Serve the control API (the default).",
    discussion: """
      A setting other than its default is logged as coordinator_setting_changed at start \
      (docs/operations.md).
      """)

  @OptionGroup var state: StateDirectoryOption

  @Option(help: "Address to listen on.")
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

  func validate() throws {
    try Self.check(
      "enrollment_alert_window_seconds", enrollmentAlertWindowSeconds, JobQueue.enrollmentLogWindowRange)
    try Self.check(
      "node_without_prekey_after_seconds", nodeWithoutPrekeyAfterSeconds, JobQueue.nodeWithoutPrekeyAfterRange
    )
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
    let queue = try await CoordinatorServer.openQueue(
      stateDirectory: state.stateDir, clock: SystemWallClock(), sleeper: ContinuousClock(),
      alerts: CoordinatorServer.alertLogger(), enrollmentLogWindow: enrollmentAlertWindowSeconds,
      nodeWithoutPrekeyAfter: nodeWithoutPrekeyAfterSeconds)
    try await CoordinatorServer.makeApplication(
      queue: queue, configuration: .init(host: host, port: port)
    ).runService()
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

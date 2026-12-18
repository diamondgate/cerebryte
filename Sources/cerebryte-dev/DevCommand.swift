import ArgumentParser
import CerebryteCore
import CerebryteJobs
import CerebryteProtocol
import Foundation

@main
struct DevCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-dev",
    abstract:
      "Insecure development tooling: sign rosters and checkpoints with the development key, add worker nodes, "
      + "and sign diagnostic jobs and their cancels as a development submitter.",
    discussion: """
      Everything this signs is accepted only by a node whose fleet-trust.json is in development mode. It \
      writes files; publish them with curl. Never part of a release.
      """,
    version: CerebryteVersion.current,
    subcommands: [FleetCommand.self, RosterCommand.self, CheckpointCommand.self, JobCommand.self]
  )
}

/// The development fleet's directory: its development key and the files it signs.
struct FleetDirectoryOption: ParsableArguments {
  @Option(help: "Development fleet directory, holding the development key. Absolute path.")
  var dir: String

  func validate() throws {
    guard dir.hasPrefix("/") else { throw ValidationError("--dir must be an absolute path.") }
  }
}

struct FleetCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "fleet", abstract: "Create a development fleet and add worker nodes to it.",
    subcommands: [Init.self, AddNode.self])

  struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract:
        "Create the development key, roster version 1, its checkpoint and the coordinator's trust file.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The coordinator's state directory, which must exist and be owner-only. Absolute path.")
    var coordinatorStateDir: String

    func validate() throws {
      guard coordinatorStateDir.hasPrefix("/") else {
        throw ValidationError("--coordinator-state-dir must be an absolute path.")
      }
    }

    func run() throws {
      let made = try DevelopmentFleet.initialize(
        fleetDirectory: fleet.dir, coordinatorStateDirectory: coordinatorStateDir,
        at: wholeSeconds(SystemWallClock().now()))
      print(
        """
        Development fleet \(made.fleetID.uuidString.lowercased()) (insecure: development key only).
        Roster document: \(made.document)
        Signed roster:   \(made.roster)
        Checkpoint:      \(made.checkpoint) (valid \(DevelopmentFleet.checkpointLifetime) s)
        Trust file:      \(made.trust)
        """)
    }
  }
}

extension FleetCommand {
  struct AddNode: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract:
        "Write the next roster document with a worker node, and the trust file into its state directory.",
      discussion: """
        The document follows the newest signed roster in the fleet directory (roster-<version>.cbo) and adds \
        the node, bound to the built-in worker role. The first node added also adds the development submitter \
        operator-1, which may submit and cancel only cerebryte.diagnostic jobs, and creates its key in the \
        fleet directory. Sign the document with `roster sign` and publish it. Writes nothing if any file it \
        would write exists.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The node's id in the roster, as given to `cerebryte-worker init`.")
    var id: String

    @Option(help: "The node's public key, as `cerebryte-worker init` printed it (base64).")
    var publicKey: String

    @Option(help: "The worker's state directory, which must exist and be owner-only. Absolute path.")
    var workerStateDir: String

    @Option(help: "A label of the node; repeat for more.")
    var label: [String] = []

    @Option(help: "The most memory the coordinator assumes the node has, in bytes.")
    var memoryCapBytes: Int64 = 64 << 30

    @Option(help: "The most CPU the coordinator assumes the node has, in thousandths of a core.")
    var cpuCapMillis: Int64 = 16_000

    func validate() throws {
      guard workerStateDir.hasPrefix("/") else {
        throw ValidationError("--worker-state-dir must be an absolute path.")
      }
      guard Data(base64Encoded: publicKey) != nil else {
        throw ValidationError("--public-key must be base64.")
      }
    }

    func run() throws {
      let added = try DevelopmentFleet.addNode(
        fleetDirectory: fleet.dir, nodeID: id, publicKey: Data(base64Encoded: publicKey) ?? Data(),
        labels: label, caps: CapacityCaps(memoryBytes: memoryCapBytes, cpuMillis: cpuCapMillis),
        workerStateDirectory: workerStateDir)
      var lines = ["Roster document: \(added.document)"]
      if let key = added.submitterKey {
        lines.append("Submitter key:   \(key) (\(DevelopmentFleet.submitterID), development only)")
      }
      lines.append("Trust file:      \(added.trust)")
      print(lines.joined(separator: "\n"))
    }
  }
}

struct RosterCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "roster", abstract: "Sign roster documents.", subcommands: [Sign.self])

  struct Sign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a roster document, exactly as written, as the successor of a signed roster.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The roster document (JSON) to sign.")
    var document: String

    @Option(help: "The signed roster it replaces. Omit for version 1.")
    var previous: String?

    @Option(help: "Where to write the signed roster. Never replaced.")
    var output: String

    func run() throws {
      let signed = try DevelopmentFleet.signRoster(
        try Data(contentsOf: URL(fileURLWithPath: document)),
        previous: try previous.map { try Data(contentsOf: URL(fileURLWithPath: $0)) },
        key: try DevelopmentFleet.loadKey(fleetDirectory: fleet.dir),
        at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(signed, to: output)
      print("Signed roster: \(output)")
    }
  }
}

struct CheckpointCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "checkpoint", abstract: "Sign roster checkpoints.", subcommands: [Sign.self])

  struct Sign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a checkpoint naming a signed roster as current now.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The signed roster the checkpoint names.")
    var roster: String

    @Option(help: "Where to write the signed checkpoint. Never replaced.")
    var output: String

    func run() throws {
      let signed = try DevelopmentFleet.signCheckpoint(
        of: try Data(contentsOf: URL(fileURLWithPath: roster)),
        key: try DevelopmentFleet.loadKey(fleetDirectory: fleet.dir),
        at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(signed, to: output)
      print("Signed checkpoint: \(output) (valid \(DevelopmentFleet.checkpointLifetime) s)")
    }
  }
}

struct JobCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "job", abstract: "Sign diagnostic jobs and their cancels as the development submitter.",
    subcommands: [Sign.self, Cancel.self])

  struct Sign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a cerebryte.diagnostic job spec under the newest signed roster.",
      discussion: "Submit it with POST /jobs; the job id printed is the one to cancel.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "How long the task waits before it reports, 0 to 86400.")
    var runSeconds: Int64 = 5

    @Option(help: "The exit code the task reports, 0 to 255.")
    var exitCode: Int64 = 0

    @Option(help: "The job's maximum runtime; past it the worker stops it as failed.")
    var maxRuntimeSeconds: Int64 = 60

    @Option(help: "The memory the job asks for, in bytes.")
    var memoryBytes: Int64 = 1 << 30

    @Option(help: "idempotent, side_effects or checkpointed.")
    var retrySafety = RetrySafety.idempotent

    @Option(help: "Where to write the signed job spec. Never replaced.")
    var output: String

    func run() throws {
      let job = try DevelopmentFleet.signJob(
        fleetDirectory: fleet.dir,
        job: DevelopmentFleet.DiagnosticJob(
          runSeconds: runSeconds, exitCode: exitCode, maxRuntimeSeconds: maxRuntimeSeconds,
          memoryBytes: memoryBytes, retrySafety: retrySafety),
        at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(job.signed, to: output)
      print(
        """
        Job spec: \(output) (valid \(DevelopmentFleet.jobLifetime) s)
        Job id:   \(job.jobID)
        """)
    }
  }

  struct Cancel: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a cancel of a job under the newest signed roster.",
      discussion: "Send it with POST /jobs/<job id>/cancel.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The job id `job sign` printed.")
    var jobID: String

    @Option(help: "Where to write the signed cancel. Never replaced.")
    var output: String

    func run() throws {
      let cancel = try DevelopmentFleet.signCancel(
        fleetDirectory: fleet.dir, jobID: jobID, at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(cancel, to: output)
      print("Job cancel: \(output) (valid \(DevelopmentFleet.cancelLifetime) s)")
    }
  }
}

extension RetrySafety: ExpressibleByArgument {}

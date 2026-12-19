import ArgumentParser
import CerebryteCore
import CerebryteJobs
import CerebryteProtocol
import Foundation

@main
struct DevCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-dev",
    abstract:
      "Insecure development tooling: sign rosters and checkpoints with the development key, add worker nodes, "
      + "read the prekey directory, sign sealed diagnostic jobs and their cancels as a development submitter, "
      + "and issue enrollment tokens and approve enrollments as the development authority.",
    discussion: """
      Everything this signs is accepted only by a node whose fleet-trust.json is in development mode. It \
      writes files; publish them with curl, or with --send where offered, to a loopback coordinator only. Never \
      part of a release.
      """,
    version: CerebryteVersion.current,
    subcommands: [
      FleetCommand.self, RosterCommand.self, CheckpointCommand.self, DirectoryCommand.self, JobCommand.self,
      EnrollmentCommand.self,
    ]
  )
}

/// Sends what a command wrote to a coordinator on this machine.
struct SendOptions: ParsableArguments {
  @Flag(help: "Also send it to the coordinator at --coordinator, and print the answer.")
  var send = false

  @Option(
    help:
      "The coordinator to send to: a loopback address literal, such as http://127.0.0.1 or http://[::1], with its port."
  )
  var coordinator = "http://127.0.0.1:23732"

  func validate() throws {
    guard send else { return }
    do {
      _ = try LoopbackCoordinator(coordinator)
    } catch {
      throw ValidationError("\(error)")
    }
  }

  /// The coordinator, when sending.
  func target() throws -> LoopbackCoordinator? { send ? try LoopbackCoordinator(coordinator) : nil }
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
    commandName: "fleet",
    abstract: "Create a development fleet, add worker nodes and set identities' status.",
    subcommands: [Init.self, AddNode.self, SetStatus.self])

  struct SetStatus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Suspend, revoke or reactivate an identity in the next roster, signed and checkpointed.",
      discussion: """
        Writes roster-<version>.json, roster-<version>.cbo and checkpoint-<version>.cbo after the newest signed \
        roster. Publish them in that order (PUT /roster, then PUT /roster/checkpoint), or use --send. Revocation \
        is final: a revoked identity is never changed again, and a new key comes with a new id. Writes nothing if \
        any file it would write exists.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The identity's id in the roster.")
    var id: String

    @Option(help: "active, suspended or revoked.")
    var status: IdentityStatus

    @OptionGroup var sending: SendOptions

    func run() async throws {
      let change = try DevelopmentFleet.setStatus(
        fleetDirectory: fleet.dir, id: id, status: status, at: wholeSeconds(SystemWallClock().now()))
      print(
        """
        Roster document: \(change.document)
        Roster:          \(change.roster) (version \(change.rosterVersion), \(id) \(status.rawValue))
        Checkpoint:      \(change.checkpoint)
        """)
      guard let coordinator = try sending.target() else { return }
      for (path, endpoint) in [(change.roster, "/roster"), (change.checkpoint, "/roster/checkpoint")] {
        let answer = try await coordinator.send(
          try Data(contentsOf: URL(fileURLWithPath: path)), to: endpoint, method: "PUT")
        print("Sent to \(coordinator.url.absoluteString)\(endpoint): \(answer.status)")
        guard (200..<300).contains(answer.status) else {
          print(String(decoding: answer.body, as: UTF8.self))
          throw ExitCode.failure
        }
      }
    }
  }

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

struct DirectoryCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "directory", abstract: "Read the prekey directory as the development submitter.",
    subcommands: [Request.self])

  struct Request: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a directory request under the newest signed roster.",
      discussion: """
        Send it with POST /directory, or with --send, and save the answer for `job sign --directory`. A request \
        is valid for \(DevelopmentFleet.directoryRequestLifetime) s and is accepted once.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "Where to write the signed request. Never replaced.")
    var output: String

    @Option(help: "Where to write the coordinator's answer, with --send. Never replaced.")
    var reply: String?

    @OptionGroup var sending: SendOptions

    func validate() throws {
      guard sending.send == (reply != nil) else {
        throw ValidationError("--reply is where --send writes the answer: give both or neither.")
      }
    }

    func run() async throws {
      let request = try DevelopmentFleet.signDirectoryRequest(
        fleetDirectory: fleet.dir, at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(request, to: output)
      print("Directory request: \(output) (valid \(DevelopmentFleet.directoryRequestLifetime) s)")
      guard let coordinator = try sending.target(), let reply else { return }
      let answer = try await coordinator.send(request, to: "/directory")
      print("Sent to \(coordinator.url.absoluteString)/directory: \(answer.status)")
      guard answer.status == 200 else {
        print(String(decoding: answer.body, as: UTF8.self))
        throw ExitCode.failure
      }
      try DevelopmentFleet.writeNew(answer.body, to: reply)
      print("Directory:         \(reply)")
    }
  }
}

struct JobCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "job",
    abstract: "Sign sealed diagnostic jobs and their cancels as the development submitter.",
    subcommands: [Sign.self, Cancel.self])

  struct Sign: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a cerebryte.diagnostic job spec, its payload sealed, under the newest signed roster.",
      discussion: """
        The payload is sealed to every node whose grant covers the job and whose prekey in the directory answer \
        passes its checks against the fleet's signed rosters; nodes left out are listed. With no such node \
        nothing is signed: a job is never sent in cleartext. Submit it with POST /jobs, or with --send; the \
        job id printed is the one to cancel.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The coordinator's answer to a directory request, as `directory request --send` saved it.")
    var directory: String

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

    @OptionGroup var sending: SendOptions

    func run() async throws {
      let job = try DevelopmentFleet.signJob(
        fleetDirectory: fleet.dir,
        job: DevelopmentFleet.DiagnosticJob(
          runSeconds: runSeconds, exitCode: exitCode, maxRuntimeSeconds: maxRuntimeSeconds,
          memoryBytes: memoryBytes, retrySafety: retrySafety),
        directory: try DevelopmentFleet.readAnswer(at: directory),
        at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(job.signed, to: output)
      var lines = [
        "Job spec:   \(output) (valid \(DevelopmentFleet.jobLifetime) s)",
        "Job id:     \(job.jobID)",
        "Sealed to:  \(job.recipients.joined(separator: ", "))",
      ]
      lines += job.leftOut.map { "Left out:   \($0.node) (\($0.reason.rawValue))" }
      lines += job.refused.map { "Refused:    a prekey of \($0.node ?? "an unknown signer") (\($0.reason))" }
      print(lines.joined(separator: "\n"))
      guard let coordinator = try sending.target() else { return }
      let answer = try await coordinator.send(job.signed, to: "/jobs")
      print("Sent to \(coordinator.url.absoluteString)/jobs: \(answer.status)")
      print(String(decoding: answer.body, as: UTF8.self))
      guard (200..<300).contains(answer.status) else { throw ExitCode.failure }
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

extension IdentityStatus: ExpressibleByArgument {}

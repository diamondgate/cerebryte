import ArgumentParser
import CerebryteCommandLine
import CerebryteCore
import CerebryteProtocol
import Foundation

@main
struct DevCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-dev",
    abstract:
      "Insecure development tooling: sign rosters, checkpoints, relay admission records and clock resets with the "
      + "development key, set identities' status, and issue enrollment tokens and approve enrollments as the "
      + "development authority.",
    discussion: """
      Everything this signs is accepted only by a node whose fleet-trust.json is in development mode. It \
      writes files; publish them with curl, or with --send where offered, to a coordinator on this Mac only. \
      Never part of a release.
      """,
    version: CerebryteVersion.current,
    subcommands: [
      FleetCommand.self, RosterCommand.self, CheckpointCommand.self, RelayCommand.self, ClockCommand.self,
      EnrollmentCommand.self,
    ]
  )

  static func main() async { await mainQuotingNothing() }
}

/// Sends what a command wrote to a coordinator on this machine.
struct SendOptions: ParsableArguments {
  @Flag(help: "Also send it to the coordinator at --coordinator, and print the answer.")
  var send = false

  @Option(
    help: """
      The coordinator to send to, on this Mac: a loopback address literal, such as http://127.0.0.1 or \
      http://[::1], or an address of one of this Mac's own interfaces, with its port.
      """)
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
    abstract: "Create a development fleet and set its identities' status.",
    subcommands: [Init.self, SetStatus.self])

  struct SetStatus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Suspend, revoke or reactivate an identity in the next roster, signed and checkpointed.",
      discussion: """
        Writes roster-<version>.json, roster-<version>.cbo and checkpoint-<version>.cbo after the newest signed \
        roster, and, when the roster names a relay, its relay admission record, \
        relay-admission-<version>-<issued at>.cbo. Publish them in that order (PUT /roster, PUT \
        /roster/checkpoint, then PUT /relay/admission), or use --send, which sends each again as the same bytes \
        while the coordinator refuses it verification_busy, and stops at the first other refusal; a record it \
        could not publish is named with the command that sends it again. Revocation is final: a revoked \
        identity is never changed again, and a new key comes with a new id. Writes nothing if any file it would \
        write exists.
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
      if let record = change.relayAdmission { print("Relay admission: \(record)") }
      guard let coordinator = try sending.target() else { return }
      try await Self.publish(change, fleetDirectory: fleet.dir, to: coordinator)
    }

    /// Publishes what `change` wrote, in order: the roster, its checkpoint, then its relay admission record, if
    /// any, each sent again as the same bytes while refused `verification_busy`. A refusal stops there; a record
    /// not published, the checkpoint's refusal included once the roster was adopted, is said through `note` with
    /// what to do.
    static func publish(
      _ change: DevelopmentFleet.StatusChange, fleetDirectory: String, to coordinator: LoopbackCoordinator,
      sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
      note: (String) -> Void = { printNote($0) }
    ) async throws {
      func send(_ path: String, to endpoint: String) async throws {
        let answer = try await coordinator.sendNotingBusy(
          try Data(contentsOf: URL(fileURLWithPath: path)), to: endpoint, sleep: sleep)
        print("Sent to \(coordinator.url.absoluteString)\(endpoint): \(answer.status)")
        guard (200..<300).contains(answer.status) else {
          print(String(decoding: answer.body, as: UTF8.self))
          throw ExitCode.failure
        }
      }
      try await send(change.roster, to: "/roster")
      try await coordinator.namingRelayAdmission(
        change.relayAdmission, fleetDirectory: fleetDirectory, note: note
      ) { try await send(change.checkpoint, to: "/roster/checkpoint") }
      guard let record = change.relayAdmission else { return }
      try await coordinator.publishRelayAdmission(
        try Data(contentsOf: URL(fileURLWithPath: record)), writtenAt: record, fleetDirectory: fleetDirectory,
        sleep: sleep)
    }
  }

  struct Init: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract:
        "Create the development key, roster version 1, its checkpoint and the coordinator's trust file.",
      discussion: """
        Roster 1 holds the built-in worker, coordinator and operator-submit roles. The coordinator, worker nodes \
        and operator devices join by enrollment (`enrollment token`); an operator device submits jobs with \
        `cerebryte`.
        """)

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

struct RosterCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "roster", abstract: "Sign roster documents.", subcommands: [Sign.self])

  struct Sign: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a roster document, exactly as written, as the successor of a signed roster.",
      discussion: """
        When the roster names a relay, also writes its relay admission record, \
        relay-admission-<version>-<issued at>.cbo, in the fleet directory: publish it with PUT /relay/admission \
        after the roster and its checkpoint. Writes nothing if either file exists.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The roster document (JSON) to sign.")
    var document: String

    @Option(help: "The signed roster it replaces. Omit for version 1.")
    var previous: String?

    @Option(help: "Where to write the signed roster. Never replaced.")
    var output: String

    func run() throws {
      let record = try DevelopmentFleet.signRosterFile(
        fleetDirectory: fleet.dir, document: document, previous: previous, output: output,
        at: wholeSeconds(SystemWallClock().now()))
      print("Signed roster: \(output)")
      if let record { print("Relay admission: \(record)") }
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

extension IdentityStatus: ExpressibleByArgument {}

extension IdentityKind: ExpressibleByArgument {}

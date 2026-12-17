import ArgumentParser
import CerebryteCore
import CerebryteProtocol
import Foundation

@main
struct DevCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-dev",
    abstract: "Insecure development tooling: sign rosters and checkpoints with the development key.",
    discussion: """
      Everything this signs is accepted only by a node whose fleet-trust.json is in development mode. It \
      writes files; publish them with curl. Never part of a release.
      """,
    version: CerebryteVersion.current,
    subcommands: [FleetCommand.self, RosterCommand.self, CheckpointCommand.self]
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
    commandName: "fleet", abstract: "Create a development fleet.", subcommands: [Init.self])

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

import ArgumentParser
import CerebryteCore

@main
struct WorkerCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-worker",
    abstract: "Run a Cerebryte worker agent.",
    version: CerebryteVersion.current
  )
}

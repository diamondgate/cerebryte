import ArgumentParser
import CerebryteCore

@main
struct Cerebryte: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte",
    abstract: "Operate a Cerebryte fleet.",
    version: CerebryteVersion.current
  )
}

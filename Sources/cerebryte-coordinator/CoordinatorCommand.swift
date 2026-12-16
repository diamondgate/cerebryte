import ArgumentParser
import CerebryteCoordinator
import CerebryteCore

@main
struct CoordinatorCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte-coordinator",
    abstract: "Run the Cerebryte coordinator (queue and scheduling).",
    version: CerebryteVersion.current
  )

  @Option(help: "Address to listen on.")
  var host = CoordinatorServer.defaultHost

  @Option(help: "Port to listen on.")
  var port = CoordinatorServer.defaultPort

  func run() async throws {
    try await CoordinatorServer.makeApplication(host: host, port: port).runService()
  }
}

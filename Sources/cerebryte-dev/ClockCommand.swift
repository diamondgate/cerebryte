import ArgumentParser
import CerebryteProtocol
import Foundation

struct ClockCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "clock", abstract: "Sign clock resets.", subcommands: [Reset.self])

  struct Reset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign a clock reset replacing a node's mark, for a node whose mark ran into the future.",
      discussion: """
        The reset names the node and the exact mark it holds, as its clock_state_changed log line \
        (high_water) or its cerebryte_clock_high_water_timestamp_seconds gauge shows it, and is valid for 300 \
        seconds. Publish it with \
        PUT /nodes/<node>/clock-reset, or --send; a coordinator relays it to its node in that node's heartbeat \
        answers. For a worker no coordinator reaches, hand it over with `cerebryte-worker clock-reset`. Never \
        replaces a file.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The node's id in the roster.")
    var node: String

    @Option(help: "The mark the reset replaces, Unix seconds: exactly the node's.")
    var replaces: Int64

    @Option(help: "Why, for the record: 1 to 256 printable ASCII characters.")
    var reason: String

    @Option(help: "Where to write the signed reset. Never replaced.")
    var output: String

    @OptionGroup var sending: SendOptions

    func run() async throws {
      let signed = try DevelopmentFleet.signClockReset(
        fleetDirectory: fleet.dir, nodeID: node, replacesHighWater: replaces, reason: reason,
        at: wholeSeconds(SystemWallClock().now()))
      try DevelopmentFleet.writeNew(signed, to: output)
      print(
        "Signed clock reset: \(output) (\(node), replacing \(replaces), valid \(ClockResetVerifier.maximumLifetime) s)"
      )
      guard let coordinator = try sending.target() else { return }
      let endpoint = "/nodes/\(node)/clock-reset"
      let answer = try await coordinator.send(signed, to: endpoint, method: "PUT")
      print("Sent to \(coordinator.url.absoluteString)\(endpoint): \(answer.status)")
      print(String(decoding: answer.body, as: UTF8.self))
      guard (200..<300).contains(answer.status) else { throw ExitCode.failure }
    }
  }
}

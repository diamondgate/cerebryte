import ArgumentParser
import CerebryteProtocol
import Foundation

struct RelayCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "relay", abstract: "Sign relay admission records.", subcommands: [Admission.self])

  struct Admission: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Sign the record of the identities the fleet's relay admits.", subcommands: [Sign.self])

    struct Sign: AsyncParsableCommand {
      static let configuration = CommandConfiguration(
        abstract: "Sign a relay admission record of a signed roster, issued now, as the vault signs one.",
        discussion: """
          The record lists the identities the roster marks for the relay that are active and unexpired now, and \
          is addressed to relay:<id> of the roster's relay record; a roster that names no relay is refused \
          (no_relay). It is of the newest signed roster in the fleet directory unless --roster names another, \
          which must verify there under the fleet's development trust, as the successor of the roster before it. \
          Writes relay-admission-<version>-<issued at>.cbo in the fleet directory unless --output names another \
          file, and never replaces a file. Publish it after its roster with PUT /relay/admission, or use --send. \
          To publish it again, send the same file: another record of the same roster signed in the same second \
          is admission_conflict. `fleet set-status` signs one with every roster that names a relay.
          """)

      @OptionGroup var fleet: FleetDirectoryOption

      @Option(help: "The signed roster the record is of. Default: the newest in the fleet directory.")
      var roster: String?

      @Option(help: "Where to write the signed record. Never replaced.")
      var output: String?

      @Option(help: "How long the record is valid, in seconds: 1 to \(RelayAdmission.maximumLifetime).")
      var lifetime = DevelopmentFleet.relayAdmissionLifetime

      @OptionGroup var sending: SendOptions

      func run() async throws {
        let signed = try DevelopmentFleet.signRelayAdmissionFile(
          fleetDirectory: fleet.dir, roster: roster, output: output, lifetime: lifetime,
          at: wholeSeconds(SystemWallClock().now()))
        print(
          "Signed relay admission: \(signed.path) (roster version \(signed.rosterVersion), "
            + "\(signed.identities) identities, valid \(signed.lifetime) s)")
        guard let coordinator = try sending.target() else { return }
        try await coordinator.publishRelayAdmission(signed.object)
      }
    }
  }
}

extension LoopbackCoordinator {
  static let relayAdmissionEndpoint = "/relay/admission"

  /// Publishes the signed relay admission record `object` with `PUT /relay/admission` and prints the answer, the
  /// coordinator's `RelayAdmissionState`; a refusal fails the command. One refused `verification_busy` is sent again
  /// as the same bytes (``sendWhileBusy(_:to:method:retrying:sleep:)``), never as a record signed again: another
  /// record of the same roster version and issued-at is `admission_conflict`.
  func publishRelayAdmission(
    _ object: Data, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws {
    let answer = try await sendNotingBusy(object, to: Self.relayAdmissionEndpoint, sleep: sleep)
    print("Sent to \(url.absoluteString)\(Self.relayAdmissionEndpoint): \(answer.status)")
    print(String(decoding: answer.body, as: UTF8.self))
    guard (200..<300).contains(answer.status) else { throw ExitCode.failure }
  }

  /// Publishes the record written at `path`, after the roster it is of, as ``publishRelayAdmission(_:sleep:)`` does.
  /// A record not published is said on standard error, with the command that sends the same file again.
  func publishRelayAdmission(
    writtenAt path: String, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws {
    do {
      try await publishRelayAdmission(try Data(contentsOf: URL(fileURLWithPath: path)), sleep: sleep)
    } catch {
      printNote("The roster is published but its relay admission record is not. Send the same record again:")
      printNote(resendCommand(forRelayAdmissionAt: path))
      throw error
    }
  }

  /// The command that publishes the record at `path` to this coordinator again, the same bytes, as the getting-started
  /// guide publishes a roster.
  func resendCommand(forRelayAdmissionAt path: String) -> String {
    let quoted = "'" + path.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    return "curl -X PUT -H 'Content-Type: \(Self.signedObjectMediaType)' --data-binary @\(quoted) "
      + "\(url.absoluteString)\(Self.relayAdmissionEndpoint)"
  }
}

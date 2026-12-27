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
          file, and then there as well, and never replaces a file. Refuses while that file exists, with --output \
          or without: another record of the same roster signed in the same second is admission_conflict. Publish \
          it after its roster with PUT \
          /relay/admission, or use --send. A record not published is named with what to do: send the same file \
          again after a refusal of the moment, or sign a new one after one it would meet again. Every command \
          that writes a roster naming a relay signs one with it.
          """)

      @OptionGroup var fleet: FleetDirectoryOption

      @Option(help: "The signed roster the record is of. Default: the newest in the fleet directory.")
      var roster: String?

      @Option(help: "Where else to write the signed record, besides the fleet directory. Never replaced.")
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
        try await coordinator.publishRelayAdmission(
          signed.object, writtenAt: signed.path, fleetDirectory: fleet.dir)
      }
    }
  }
}

extension LoopbackCoordinator {
  static let relayAdmissionEndpoint = "/relay/admission"

  /// Publishes the signed relay admission record `object`, written at `path` for the fleet in `fleetDirectory`, with
  /// `PUT /relay/admission`, and prints the answer, the coordinator's `RelayAdmissionState`. One refused
  /// `verification_busy` is sent again as the same bytes (``sendWhileBusy(_:to:method:retrying:sleep:)``), never as a
  /// record signed again: another record of the same roster version and issued-at is `admission_conflict`. A record
  /// not published fails the command, said on standard error with what to do next
  /// (``notPublishedNote(refusal:writtenAt:fleetDirectory:)``).
  func publishRelayAdmission(
    _ object: Data, writtenAt path: String, fleetDirectory: String,
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws {
    let answer: (status: Int, body: Data)
    do {
      answer = try await sendNotingBusy(object, to: Self.relayAdmissionEndpoint, sleep: sleep)
    } catch {
      printNote(notPublishedNote(refusal: nil, writtenAt: path, fleetDirectory: fleetDirectory))
      throw error
    }
    print("Sent to \(url.absoluteString)\(Self.relayAdmissionEndpoint): \(answer.status)")
    print(String(decoding: answer.body, as: UTF8.self))
    guard !(200..<300).contains(answer.status) else { return }
    printNote(notPublishedNote(refusal: answer, writtenAt: path, fleetDirectory: fleetDirectory))
    throw ExitCode.failure
  }

  /// Runs `steps`, what is published after a roster the coordinator adopted and before the roster's relay admission
  /// record at `record`. If one fails, the record is never sent, so it is named as not published, through `note`,
  /// with the command that sends it, before the failure is passed on.
  func namingRelayAdmission(
    _ record: String?, fleetDirectory: String, note: (String) -> Void, after steps: () async throws -> Void
  ) async throws {
    do {
      try await steps()
    } catch {
      if let record {
        note(notPublishedNote(refusal: nil, writtenAt: record, fleetDirectory: fleetDirectory))
      }
      throw error
    }
  }

  /// What to do about the record at `path` that `refusal` refused, or that got no answer when it is nil. The same
  /// bytes are worth sending again only past a refusal of the moment, a 5xx such as `verification_busy`,
  /// `store_unavailable`, `roster_unavailable` or `roster_stale`, or a failure to reach the coordinator. Any other
  /// refusal, such as `roster_not_current`, `expired`, `admission_conflict` or `stale_admission`, refuses them again:
  /// a new record is signed instead.
  func notPublishedNote(
    refusal: (status: Int, body: Data)?, writtenAt path: String, fleetDirectory: String
  ) -> String {
    guard let refusal, refusal.status < 500 else {
      return "The relay admission record \(path) is not published. Send the same record again:\n"
        + resendCommand(forRelayAdmissionAt: path)
    }
    let reason = Self.reason(of: refusal.body) ?? "status \(refusal.status)"
    return "The relay admission record \(path) is not published, and sending it again cannot succeed "
      + "(\(reason)). Sign a new one of the newest roster and send it:\n"
      + "cerebryte-dev relay admission sign --dir \(Self.shellQuoted(fleetDirectory)) --send --coordinator "
      + Self.shellQuoted(url.absoluteString)
  }

  /// The command that publishes the record at `path` to this coordinator again, the same bytes, as the getting-started
  /// guide publishes a roster.
  func resendCommand(forRelayAdmissionAt path: String) -> String {
    "curl -X PUT -H 'Content-Type: \(Self.signedObjectMediaType)' --data-binary @\(Self.shellQuoted(path)) "
      + Self.shellQuoted("\(url.absoluteString)\(Self.relayAdmissionEndpoint)")
  }

  /// `text` as one word to a POSIX shell.
  private static func shellQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
  }
}

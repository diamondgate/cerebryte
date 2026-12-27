import ArgumentParser
import CerebryteCore
import CerebryteEnrollment
import CerebryteProtocol
import Foundation

struct EnrollmentCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "enrollment",
    abstract: "Issue enrollment tokens and approve enrollments as the development authority.",
    discussion: """
      The development key is the authority. Its ledger, prekeys and a record of what it did, with no token and \
      no word, live in the fleet directory; one command uses them at a time.
      """,
    subcommands: [Prekey.self, RandomID.self, Token.self, Pending.self, Approve.self, Deny.self])

  struct Prekey: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Publish the authority's prekey, a new one when the newest has less than a day left.",
      discussion:
        "Send it with PUT /enrollment/authority, or with --send. Sending the same one again is harmless.")

    @OptionGroup var fleet: FleetDirectoryOption
    @OptionGroup var sending: SendOptions

    func run() async throws {
      let prekey = try DevelopmentFleet.ensurePrekey(fleetDirectory: fleet.dir, clock: UnguardedSystemClock())
      print("Authority prekey: \(prekey.path)\(prekey.isNew ? " (new)" : "")")
      guard let coordinator = try sending.target() else { return }
      try await publish(prekey.object, to: "/enrollment/authority", at: coordinator)
    }
  }

  struct RandomID: ParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "random-id",
      abstract: "Print a new random roster id, for a token's --id and the device's enroll.",
      discussion: """
        The id is \(EnrollmentGrant.randomIDLength) characters, each drawn uniformly by the system's secure \
        generator from \(String(EnrollmentGrant.randomIDAlphabet)), and is the only line on standard output, so \
        that a shell keeps it: id=$(cerebryte-dev enrollment random-id). Give it to `enrollment token --id "$id"` \
        and to the device's enroll, so that the bundle can be piped from one to the other. It reads and writes \
        nothing else. Session hellos show roster ids to anyone who sees them, such as a relay, and an id that tells \
        nothing about the device tells them nothing.
        """)

    func run() { print(EnrollmentGrant.randomID()) }
  }

  struct Token: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Issue a single-use token for a node or an operator device and print its bundle.",
      discussion: """
        Writes the token's announcement, enrollment-token-<token id>.cbo, and publishes a new authority prekey \
        first if one is needed. Publish both (PUT /enrollment/authority, then PUT /enrollment/tokens/<token id>), \
        or use --send, before the device uses the bundle. The bundle is the only line on standard output, for \
        the device's enrollment, such as `cerebryte-worker enroll --bundle -` on a node: it is a secret until \
        used, and is never written. The bundle names --coordinator as the address the device sends to: \
        `cerebryte enroll` sends there unless given its own --coordinator. Without --send it may be any address \
        the device reaches the coordinator at. A token is valid for \(EnrollmentToken.lifetime) s. A node is bound \
        to the worker role with capacity caps unless told otherwise; an operator device to operator-submit, with \
        none. Session hellos show roster ids to anyone who sees them, such as a relay, so give an id from \
        `enrollment random-id`, and the same id to the device's enroll, as its --node-id or --id: then the bundle \
        can be piped from this command to it. Without --id the token is for a random id drawn here, shown on \
        standard error with the token id. An id that describes the device is for local development only.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The kind of identity: node or operator-device.")
    var kind = IdentityKind.node

    @Option(help: "The device's id in the roster: a new id, never one a roster held. Default: a random id.")
    var id: String?

    @Option(help: "Who owns the device.")
    var owner = "operator"

    @Option(help: "The device's class.")
    var deviceClass = "mac"

    @Option(help: "A label of the device; repeat for more.")
    var label: [String] = []

    @Option(help: "A role the device is bound to; repeat for more. Default: worker, or operator-submit.")
    var role: [String] = []

    @Option(
      help: """
        A tier every binding is held to; repeat for more. A device held to tiers whose ceremony is auto, such as \
        routine, is within the enrollment ceiling.
        """)
    var tier: [String] = []

    @Option(help: "The most memory the coordinator assumes a node has, in bytes. Default: 64 GiB.")
    var memoryCapBytes: Int64?

    @Option(
      help: "The most CPU the coordinator assumes a node has, in thousandths of a core. Default: 16000.")
    var cpuCapMillis: Int64?

    @Option(help: "The id this device replaces: approval revokes it in the same roster version.")
    var supersedes: String?

    @OptionGroup var sending: SendOptions

    func validate() throws {
      guard Self.kinds.contains(kind) else {
        throw ValidationError("--kind must be node or operator-device.")
      }
      guard kind == .node || (memoryCapBytes == nil && cpuCapMillis == nil) else {
        throw ValidationError("only a node has capacity caps.")
      }
      // Only the built-in roles are known before the roster is read; the roster refuses any other at approval.
      for name in roles {
        guard let builtin = DevelopmentFleet.builtinRoles.first(where: { $0.name == name }) else { continue }
        let permissions = builtin.grants.compactMap { grant in
          Permission.catalog.first { $0.name == grant.permission }
        }
        guard permissions.allSatisfy({ $0.boundTo.allows(kind) }) else {
          throw ValidationError(
            "the \(name) role holds permissions an identity of kind \(kind.rawValue) may not hold.")
        }
        guard tier.isEmpty || permissions.contains(where: { $0.scopes.contains(.tiers) }) else {
          throw ValidationError(
            "no permission of the \(name) role is held to tiers, so --tier narrows nothing.")
        }
      }
    }

    /// The kinds a token is issued for here: those that enroll.
    static let kinds: [IdentityKind] = [.node, .operatorDevice]

    /// The roles the token binds: those given, or the kind's default.
    var roles: [String] { role.isEmpty ? [kind == .node ? "worker" : "operator-submit"] : role }

    /// What the token grants, to the identity `id`.
    func grant(id: String) -> EnrollmentGrant {
      let scope = tier.isEmpty ? nil : GrantScope(tiers: tier)
      return EnrollmentGrant(
        kind: kind, id: id, owner: owner, deviceClass: deviceClass, labels: label,
        bindings: roles.map { RoleBinding(role: $0, scope: scope, expires: nil) },
        capacityCaps: kind == .node
          ? CapacityCaps(memoryBytes: memoryCapBytes ?? 64 << 30, cpuMillis: cpuCapMillis ?? 16_000) : nil,
        supersedes: supersedes)
    }

    func run() async throws {
      // Drawn once, so that the token is issued for the id the note shows.
      let grant = grant(id: id ?? EnrollmentGrant.randomID())
      let issued = try DevelopmentFleet.issueToken(
        fleetDirectory: fleet.dir, grant: grant, addressHint: sending.coordinator,
        clock: UnguardedSystemClock())
      let tokenID = issued.bundle.token.id.uuidString.lowercased()
      printNote("Token \(tokenID) for \(grant.id), valid \(EnrollmentToken.lifetime) s")
      printNote("Announcement:     \(issued.announcement)")
      printNote("Authority prekey: \(issued.prekey.path)\(issued.prekey.isNew ? " (new)" : "")")
      if let coordinator = try sending.target() {
        try await publish(issued.prekey.object, to: "/enrollment/authority", at: coordinator)
        try await publish(issued.announced, to: "/enrollment/tokens/\(tokenID)", at: coordinator)
      }
      print(issued.bundle.line)
    }
  }

  struct Pending: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List the enrollment requests pending, with the words to compare.",
      discussion: """
        With --send, first asks the coordinator for the requests it holds (POST /enrollment/requests/pending) and \
        takes them in. A request refused is refused once: the ledger keeps the refusal until the request's token \
        expires, and later runs skip it. Each request shows the first six of its twelve words; the device shows \
        all twelve. Approve only when they match, typing the last six the device shows.
        """)

    @OptionGroup var fleet: FleetDirectoryOption
    @OptionGroup var sending: SendOptions

    @Option(
      help: """
        Refused requests the ledger keeps at most; past it, the oldest is dropped, and may be refused again. \
        From \(EnrollmentAuthority.maximumRefusalsRange.lowerBound) to \
        \(EnrollmentAuthority.maximumRefusalsRange.upperBound).
        """)
    var refusalsMax = EnrollmentAuthority.defaultMaximumRefusals

    func validate() throws {
      let range = EnrollmentAuthority.maximumRefusalsRange
      guard range.contains(refusalsMax) else {
        throw ValidationError("--refusals-max must be from \(range.lowerBound) to \(range.upperBound).")
      }
    }

    func run() async throws {
      let clock = UnguardedSystemClock()
      var pending: [PendingApproval]
      if let coordinator = try sending.target() {
        let request = try DevelopmentFleet.signPendingRequest(fleetDirectory: fleet.dir, clock: clock)
        let answer = try await publish(
          request, to: "/enrollment/requests/pending", at: coordinator, method: "POST")
        let received = try DevelopmentFleet.receiveRequests(
          fleetDirectory: fleet.dir, answer: answer, maximumRefusals: refusalsMax, clock: clock)
        for refused in received.refused { printNote(Self.describe(refused)) }
        if received.droppedRefusals > 0 {
          printNote(
            "Dropped \(received.droppedRefusals) of the oldest refusals from the ledger, past --refusals-max "
              + "\(refusalsMax): a request among them may be refused again.")
        }
        pending = received.pending
      } else {
        pending = try DevelopmentFleet.pendingApprovals(fleetDirectory: fleet.dir, clock: clock)
      }
      guard !pending.isEmpty else {
        print("No request is pending.")
        return
      }
      let head = try DevelopmentFleet.withAuthority(fleetDirectory: fleet.dir, clock: clock) {
        $0.head.document
      }
      print(pending.map { Self.describe($0, under: head) }.joined(separator: "\n\n"))
    }

    /// A refusal, with the id its token was issued for when the request names a token the ledger holds: a request
    /// made for any other id is sealed to it and does not open (`payload_unseal_failed`), so the id the device gave
    /// cannot be shown, only the one it had to give. The refused request used up the coordinator's one slot for the
    /// token, so no request under it can follow, and the line says to issue a new token.
    static func describe(_ refused: DevelopmentFleet.RefusedRequest) -> String {
      let request = refused.requestID?.uuidString.lowercased() ?? "an unreadable request"
      let token = refused.tokenGrantID.map { "; the token is for \($0); issue a new token" } ?? ""
      return "Refused:  \(request) (\(refused.reason)\(token))"
    }

    /// `pending` as the operator approves it under `head`, with the relay marks the identity would carry from the
    /// one it supersedes, which approval reads from the head again.
    static func describe(_ pending: PendingApproval, under head: RosterDocument) -> String {
      let claim = pending.claim
      let relay = pending.grant.relayMarks(carriedIn: head)
      let caps =
        pending.grant.capacityCaps.map {
          "memory \($0.memoryBytes.map(String.init) ?? "none") bytes, "
            + "CPU \($0.cpuMillis.map(String.init) ?? "none") millis"
        } ?? "none"
      var lines = [
        "Request \(pending.requestID.uuidString.lowercased())",
        "  Identity:     \(claim.id) (\(claim.kind.rawValue)), owner \(pending.grant.owner), "
          + "device class \(pending.grant.deviceClass)",
        "  Labels:       \(pending.grant.labels.isEmpty ? "none" : pending.grant.labels.joined(separator: ", "))",
        "  Roles:        \(pending.grant.bindings.map(\.role).joined(separator: ", "))",
        "  Caps:         \(caps)",
        "  Relay:        \(EnrollmentCommand.describe(relay ?? []))",
        "  Identity key: \(protection(claim.identityKey))",
      ]
      if let presence = claim.presenceKey { lines.append("  Presence key: \(protection(presence))") }
      lines.append(
        "  Confirmed:    \(claim.confirmation == .localConsole ? "at the device's console" : "remotely")")
      if let replacement = pending.replacement {
        lines.append("  Replaces:     \(pending.grant.supersedes ?? "none") (\(replacement.rawValue))")
      }
      if pending.ceilingApplies {
        lines.append("  Ceiling:      applies (a remote confirmation or a software key)")
      }
      lines.append(
        "  Words:        \(pending.fingerprint.groups.map { $0.joined(separator: " ") }.joined(separator: "  "))  "
          + "then the last six the device shows")
      return lines.joined(separator: "\n")
    }

    private static func protection(_ key: RosterPublicKey) -> String {
      "ML-DSA \(key.protection.mldsa.rawValue), ECDSA \(key.protection.ecdsa.rawValue)"
    }
  }

  struct Approve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Approve a pending request, once its words match.",
      discussion: """
        Reads the last six words the device shows from standard input, never from the command line. On a match, \
        writes the next roster, roster-<version>.cbo, its checkpoint, checkpoint-<version>.cbo, and the response, \
        enrollment-response-<request id>.cbo, and, when the roster names a relay, its relay admission record, \
        relay-admission-<version>-<issued at>.cbo. Publish them in that order (PUT /roster, PUT \
        /roster/checkpoint, PUT /enrollment/requests/<request id>/response, then PUT /relay/admission), or use \
        --send; a record it could not publish is named with the command that sends it again. \
        \(EnrollmentAuthority.fingerprintAttempts) wrong attempts refuse the request. If a run stops after the \
        approval was decided, run this again for the same request to finish it; it asks for no words then.
        """)

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The request id, as `enrollment pending` shows it.")
    var request: String

    @OptionGroup var sending: SendOptions

    func run() async throws {
      let requestID = try parsedRequestID(request)
      let approved = try DevelopmentFleet.approve(
        fleetDirectory: fleet.dir, requestID: requestID,
        typedWords: {
          printNote("Type the last six words the device shows:")
          guard let typed = readLine(strippingNewline: true) else {
            throw ValidationError("no words were given on standard input.")
          }
          return typed
        }, clock: UnguardedSystemClock())
      if approved.resumed { printNote("Finished the approval an earlier run decided.") }
      print(Self.describe(approved))
      guard let coordinator = try sending.target() else { return }
      try await Self.publish(approved, fleetDirectory: fleet.dir, to: coordinator)
    }

    /// What `approved` wrote, by path, and the relay marks the identity carries in its roster.
    static func describe(_ approved: DevelopmentFleet.Approved) -> String {
      var lines = [
        "Roster:     \(approved.roster) (version \(approved.rosterVersion))",
        "Checkpoint: \(approved.checkpoint)",
        "Response:   \(approved.response)",
        "Relay:      \(EnrollmentCommand.describe(approved.relay))",
      ]
      if let record = approved.relayAdmission { lines.append("Relay admission: \(record)") }
      return lines.joined(separator: "\n")
    }

    /// Publishes what `approved` wrote, in order: the roster, its checkpoint, the response, then the roster's relay
    /// admission record, if any, last, so that a record refused leaves the device's enrollment whole. A record not
    /// published, the checkpoint's or the response's refusal included once the roster was adopted, is said through
    /// `note` with what to do.
    static func publish(
      _ approved: DevelopmentFleet.Approved, fleetDirectory: String, to coordinator: LoopbackCoordinator,
      note: (String) -> Void = { printNote($0) }
    ) async throws {
      func send(_ path: String, to endpoint: String) async throws {
        try await cerebryte_dev.publish(
          try Data(contentsOf: URL(fileURLWithPath: path)), to: endpoint, at: coordinator)
      }
      try await send(approved.roster, to: "/roster")
      try await coordinator.namingRelayAdmission(
        approved.relayAdmission, fleetDirectory: fleetDirectory, note: note
      ) {
        try await send(approved.checkpoint, to: "/roster/checkpoint")
        try await send(
          approved.response, to: "/enrollment/requests/\(approved.requestID.uuidString.lowercased())/response"
        )
      }
      guard let record = approved.relayAdmission else { return }
      try await coordinator.publishRelayAdmission(
        try Data(contentsOf: URL(fileURLWithPath: record)), writtenAt: record, fleetDirectory: fleetDirectory)
    }
  }

  struct Deny: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Deny a pending request.",
      discussion: "Nothing is sent: the device gives up once the coordinator no longer holds the request.")

    @OptionGroup var fleet: FleetDirectoryOption

    @Option(help: "The request id, as `enrollment pending` shows it.")
    var request: String

    func run() throws {
      let requestID = try parsedRequestID(request)
      try DevelopmentFleet.deny(
        fleetDirectory: fleet.dir, requestID: requestID, clock: UnguardedSystemClock())
      print("Denied \(requestID.uuidString.lowercased()).")
    }
  }
}

extension EnrollmentCommand {
  /// Relay marks as the screens show them: the uses, or `none`.
  static func describe(_ marks: [RelayUse]) -> String {
    marks.isEmpty ? "none" : marks.map(\.rawValue).joined(separator: ", ")
  }
}

private func parsedRequestID(_ text: String) throws -> UUID {
  guard let id = UUID(uuidString: text) else { throw DevelopmentFleetError.invalidRequestID(text) }
  return id
}

/// Sends `object` to `path`, notes the status on standard error, and answers the body of a success; anything else
/// is printed and fails the command. A refusal `verification_busy` is sent again, a few times, after the wait it
/// gives (``LoopbackCoordinator/sendWhileBusy(_:to:method:retrying:sleep:)``).
@discardableResult
private func publish(
  _ object: Data, to path: String, at coordinator: LoopbackCoordinator, method: String = "PUT"
) async throws -> Data {
  let answer = try await coordinator.sendNotingBusy(object, to: path, method: method)
  printNote("Sent to \(coordinator.url.absoluteString)\(path): \(answer.status)")
  guard (200..<300).contains(answer.status) else {
    printNote(String(decoding: answer.body, as: UTF8.self))
    throw ExitCode.failure
  }
  return answer.body
}

/// Writes `line` to standard error, keeping standard output for what a later command reads.
func printNote(_ line: String) {
  FileHandle.standardError.write(Data("\(line)\n".utf8))
}

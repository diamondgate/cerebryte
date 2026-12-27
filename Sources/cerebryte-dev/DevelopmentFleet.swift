import CerebryteCore
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** A development fleet: rosters and checkpoints signed by the development key
/// alone, which only a node whose `fleet-trust.json` is in development mode accepts. Never part of a release.
enum DevelopmentFleet {
  static let keyFileName = "development-signing-key"
  static let rosterLifetime: Int64 = 3600
  static let checkpointLifetime: Int64 = 600
  /// What a relay admission record is valid for unless told otherwise; at most ``RelayAdmission/maximumLifetime``.
  static let relayAdmissionLifetime: Int64 = 3600

  /// What `fleet init` wrote, by path.
  struct Initialized: Equatable {
    let fleetID: UUID
    let document: String
    let roster: String
    let checkpoint: String
    let trust: String
  }

  /// Creates the development key in `fleetDirectory` (mode 0600), a version 1 roster document with the built-in roles
  /// and throwaway vault-node and console public keys, the roster signed, its checkpoint, and `fleet-trust.json` in
  /// the coordinator's state directory.
  /// Refuses, before writing anything, if any of them exists or the state directory, or the fleet directory if it
  /// exists, is not owner-only; takes back what it wrote if a later step fails.
  static func initialize(
    fleetDirectory: String, coordinatorStateDirectory: String, at now: Int64
  ) throws -> Initialized {
    let fleetID = UUID()
    let keyPath = "\(fleetDirectory)/\(keyFileName)"
    let paths = Initialized(
      fleetID: fleetID, document: "\(fleetDirectory)/roster-1.json", roster: "\(fleetDirectory)/roster-1.cbo",
      checkpoint: "\(fleetDirectory)/checkpoint-1.cbo",
      trust: FleetTrustFile.path(in: coordinatorStateDirectory))
    try OwnerOnlyPath.checkDirectory(coordinatorStateDirectory)
    if try exists(fleetDirectory) { try OwnerOnlyPath.checkDirectory(fleetDirectory) }
    for path in [paths.trust, keyPath, paths.document, paths.roster, paths.checkpoint]
    where try exists(path) {
      throw DevelopmentFleetError.exists(path)
    }
    let createdDirectory = mkdir(fleetDirectory, 0o700) == 0
    if !createdDirectory, errno != EEXIST { throw DevelopmentFleetError.cannotCreate(fleetDirectory) }
    // Everything this run writes, taken back if a later step fails, so the run can simply be repeated.
    var written: [String] = []
    do {
      let key = try DevelopmentSigningKeyFile.loadOrCreate(at: keyPath)
      written.append(keyPath)
      let body = try encoded(try genesis(fleetID: fleetID))
      let roster = try signRoster(body, previous: nil, key: key, at: now)
      let checkpoint = try signCheckpoint(of: roster, key: key, at: now)
      for (contents, path) in [
        (body, paths.document), (roster, paths.roster), (checkpoint, paths.checkpoint),
      ] {
        try writeNew(contents, to: path)
        written.append(path)
      }
      try FleetTrustFile.create(
        FleetTrust(fleetID: fleetID, rosters: .insecureDevelopment(developmentKey: key.publicKey)),
        in: coordinatorStateDirectory)
    } catch {
      for path in written.reversed() { unlink(path) }
      if createdDirectory { rmdir(fleetDirectory) }
      throw error
    }
    return paths
  }

  /// Signs `body`, a roster document, as the successor of the signed roster `previous` (none for version 1).
  /// The body is signed exactly as given, once it is strict I-JSON for a roster.
  /// Signs the roster document at `document` as the successor of the signed roster at `previous`, none for version
  /// 1, into `output`, holding the enrollment lock: approval and status changes write the next roster too. When the
  /// roster names a relay, also writes its relay admission record at `now`, by
  /// ``relayAdmissionPath(fleetDirectory:rosterVersion:issuedAt:)``, and answers where; adopting the roster drops the
  /// record a holder had. Refuses, before writing anything, if either file exists; takes the roster back if the
  /// record cannot be written.
  @discardableResult
  static func signRosterFile(
    fleetDirectory: String, document: String, previous: String?, output: String, at now: Int64
  ) throws -> String? {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      let body = try Data(contentsOf: URL(fileURLWithPath: document))
      let key = try loadKey(fleetDirectory: fleetDirectory)
      let signed = try signRoster(
        body, previous: try previous.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }, key: key, at: now
      )
      let roster = try StrictJSONBody.decode(RosterDocument.self, from: body)
      let admission = try roster.relay.map { _ in
        (
          path: relayAdmissionPath(
            fleetDirectory: fleetDirectory, rosterVersion: roster.version, issuedAt: now),
          object: try signRelayAdmission(of: roster, key: key, at: now)
        )
      }
      for path in [output] + [admission?.path].compactMap({ $0 }) where try exists(path) {
        throw DevelopmentFleetError.exists(path)
      }
      try writeNew(signed, to: output)
      guard let admission else { return nil }
      do {
        try writeNew(admission.object, to: admission.path)
      } catch {
        unlink(output)
        throw error
      }
      return admission.path
    }
  }

  static func signRoster(
    _ body: Data, previous: Data?, key: SoftwareCompositeSigningKey, at now: Int64
  ) throws -> Data {
    let document = try StrictJSONBody.decode(RosterDocument.self, from: body)
    let replacing = try previous.map { try Self.document(of: $0).version } ?? 0
    return try sign(
      .roster, body: body, fleetID: document.fleetID, epoch: document.epoch, rosterVersion: replacing,
      lifetime: rosterLifetime, key: key, at: now)
  }

  /// Signs a checkpoint naming the signed roster `roster` as current now.
  static func signCheckpoint(of roster: Data, key: SoftwareCompositeSigningKey, at now: Int64) throws -> Data
  {
    let document = try document(of: roster)
    let body = try JSONEncoder().encode(
      CheckpointBody(rosterHash: try SignedObject(parsing: roster).contentHash))
    return try sign(
      .rosterCheckpoint, body: body, fleetID: document.fleetID, epoch: document.epoch,
      rosterVersion: document.version, lifetime: checkpointLifetime, key: key, at: now)
  }

  /// Signs a `clock-reset` replacing `nodeID`'s mark `replacesHighWater`, under the newest signed roster, for as long
  /// as a reset may last. The node must be listed there.
  static func signClockReset(
    fleetDirectory: String, nodeID: String, replacesHighWater: Int64, reason: String, at now: Int64
  ) throws -> Data {
    let body = ClockResetBody(nodeID: nodeID, replacesHighWater: replacesHighWater, reason: reason)
    guard body.isValid else { throw DevelopmentFleetError.invalidClockReset }
    return try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      let latest = try latestRoster(in: fleetDirectory)
      guard let identity = latest.document.identities.first(where: { $0.id == nodeID }) else {
        throw DevelopmentFleetError.identityNotListed(nodeID)
      }
      // Only a node keeps a mark, a worker or the coordinator, which is listed as one.
      guard identity.kind == .node else {
        throw DevelopmentFleetError.identityNotANode(nodeID, kind: identity.kind.rawValue)
      }
      return try sign(
        .clockReset, body: try JSONEncoder().encode(body), fleetID: latest.document.fleetID,
        epoch: latest.document.epoch, rosterVersion: latest.document.version,
        lifetime: ClockResetVerifier.maximumLifetime, key: try loadKey(fleetDirectory: fleetDirectory),
        at: now)
    }
  }

  /// Signs a `relay-admission` of `roster` issued at `now`, valid for `lifetime` seconds: the roster's projection at
  /// `now`, addressed to the relay its `relay` record names, under that roster's version and epoch. Refuses a
  /// lifetime outside 1 to ``RelayAdmission/maximumLifetime`` seconds, and a roster that names no relay.
  static func signRelayAdmission(
    of roster: RosterDocument, key: SoftwareCompositeSigningKey, lifetime: Int64 = relayAdmissionLifetime,
    at now: Int64
  ) throws -> Data {
    guard (1...RelayAdmission.maximumLifetime).contains(lifetime) else {
      throw DevelopmentFleetError.invalidRelayAdmissionLifetime(lifetime)
    }
    guard let relay = roster.relay else { throw DevelopmentFleetError.noRelay(roster.version) }
    let body = try JSONEncoder().encode(RelayAdmission.projection(of: roster, at: now))
    return try sign(
      .relayAdmission, body: body, fleetID: roster.fleetID, epoch: roster.epoch,
      rosterVersion: roster.version, lifetime: lifetime, key: key, at: now,
      audience: RelayAdmission.audience(relayID: relay.id))
  }

  /// Where a relay admission record of roster `rosterVersion` issued at `issuedAt` is written unless told otherwise.
  /// Records of one roster differ by their issued-at, and a second record in the same second is refused for the file
  /// the first left: the two would be `admission_conflict`.
  static func relayAdmissionPath(fleetDirectory: String, rosterVersion: UInt64, issuedAt: Int64) -> String {
    "\(fleetDirectory)/relay-admission-\(rosterVersion)-\(issuedAt).cbo"
  }

  static func loadKey(fleetDirectory: String) throws -> SoftwareCompositeSigningKey {
    let path = "\(fleetDirectory)/\(keyFileName)"
    guard FileManager.default.fileExists(atPath: path) else { throw DevelopmentFleetError.noKey(path) }
    return try DevelopmentSigningKeyFile.loadOrCreate(at: path)
  }

  /// Whether anything is at `path`, symlinks included; a path that cannot be looked up is an error.
  static func exists(_ path: String) throws -> Bool {
    var status = stat()
    if lstat(path, &status) == 0 { return true }
    guard errno == ENOENT else { throw DevelopmentFleetError.unreadable(path, errno: errno) }
    return false
  }

  static func writeNew(_ contents: Data, to path: String) throws {
    try contents.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
  }

  private static func sign(
    _ type: ObjectType, body: Data, fleetID: UUID, epoch: UInt64, rosterVersion: UInt64, lifetime: Int64,
    key: SoftwareCompositeSigningKey, at now: Int64, audience: String = RosterVerifier.audience
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: now, expiresAt: now + lifetime, epoch: epoch,
      rosterVersion: rosterVersion, signer: .developmentKey, audience: audience)
    return try SignedObject.sign(header: header, body: body, signers: [.identity(.developmentKey, key)])
      .encoded
  }

  private static func document(of roster: Data) throws -> RosterDocument {
    try StrictJSONBody.decode(RosterDocument.self, from: try SignedObject(parsing: roster).body)
  }

  /// Version 1: the built-in roles; a vault node and a console, each with throwaway public keys whose private halves
  /// are discarded, since under development trust the development key signs everything that follows. Every other
  /// identity, the operator's devices among them, joins by enrollment.
  private static func genesis(fleetID: UUID) throws -> RosterDocument {
    let software = KeyProtection(mldsa: .software, ecdsa: .software)
    func throwaway() throws -> RosterPublicKey {
      RosterPublicKey(
        publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation, protection: software)
    }
    return RosterDocument(
      fleetID: fleetID, version: 1, previousHash: nil, epoch: 1,
      minimumEngineVersion: CerebryteVersion.current,
      minimumSuite: 1,
      tiers: [RosterTier(name: "routine", ceremony: .auto)], roles: builtinRoles,
      identities: [
        RosterIdentity(
          id: "vault-1", kind: .node, owner: "operator", identityKey: try throwaway(), presenceKey: nil,
          deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil,
          capacityCaps: CapacityCaps(memoryBytes: 8 << 30, cpuMillis: 4_000)),
        RosterIdentity(
          id: "console-1", kind: .console, owner: "operator", identityKey: try throwaway(),
          presenceKey: try throwaway(), deviceClass: "mac", labels: [], bindings: [], status: .active,
          expires: nil, capacityCaps: nil),
      ],
      vaultNodes: ["vault-1"], releaseKeys: [], recoveryKey: nil)
  }

  static func encoded(_ document: RosterDocument) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(document)
  }
}

enum DevelopmentFleetError: Error, Equatable, CustomStringConvertible {
  case cannotCreate(String)
  case exists(String)
  case unreadable(String, errno: Int32)
  case noKey(String)
  case noRoster(String)
  case misnamedRoster(String)
  case coordinatorNotLoopback(String)
  case answerTooLarge(String)
  case malformedLedger(String)
  case malformedPrekey(String)
  case malformedPendingReply
  case notPending(String)
  case enrollmentBusy(String)
  case notOwnerOnly(String)
  case invalidRequestID(String)
  case identityNotListed(String)
  case identityNotANode(String, kind: String)
  case identityRevoked(String)
  case statusUnchanged(String, String)
  case authorityRefused(String)
  /// The authority refused a token as `invalid_grant` whose grant cannot hold these relay marks of the identity it
  /// supersedes.
  case relayMarksNotHeld(superseded: String, marks: [String])
  case approvalUnfinished(String)
  case malformedApproval(String)
  case invalidClockReset
  case noRelay(UInt64)
  case invalidRelayAdmissionLifetime(Int64)
  case notADevelopmentRoster(String, reason: String)
  case relayAdmissionSignedThisSecond(String)

  var description: String {
    switch self {
    case .cannotCreate(let path): "cannot create \(path)"
    case .exists(let path): "\(path) exists already; nothing was written"
    case .unreadable(let path, let code): "cannot look up \(path): \(String(cString: strerror(code)))"
    case .noKey(let path): "no development key at \(path); run `cerebryte-dev fleet init` first"
    case .noRoster(let directory): "no signed roster (roster-<version>.cbo) in \(directory)"
    case .misnamedRoster(let path): "\(path) holds another roster version than its name says"
    case .coordinatorNotLoopback(let address):
      "\(address) is not a coordinator on this Mac: --send reaches only a loopback address literal, such as "
        + "http://127.0.0.1 or http://[::1], or an address of one of this Mac's own interfaces, with a port"
    case .answerTooLarge(let source):
      "the answer from \(source) is larger than any a coordinator sends (\(LoopbackCoordinator.answerLimit) bytes)"
    case .malformedLedger(let path):
      "\(path) is not an enrollment ledger this version reads; nothing was changed"
    case .malformedPrekey(let path): "\(path) is not a signed enrollment-prekey; nothing was changed"
    case .malformedPendingReply:
      "the answer is not the JSON `POST /enrollment/requests/pending` answers; nothing was taken in"
    case .notPending(let id):
      "request \(id) is not pending: take it in first with `enrollment pending --send`"
    case .enrollmentBusy(let path): "another enrollment command holds \(path); nothing was changed"
    case .notOwnerOnly(let path):
      "\(path) is not a regular file of ours closed to others; nothing was written"
    case .invalidRequestID(let id): "\(id) is not a request id: a UUID"
    case .identityNotListed(let id): "the newest signed roster does not list \(id); nothing was written"
    case .identityNotANode(let id, let kind):
      "\(id) is a \(kind), which keeps no clock mark: a reset names a node or the coordinator; nothing was written"
    case .identityRevoked(let id):
      "\(id) is revoked, which is final: enroll a new id instead; nothing was written"
    case .statusUnchanged(let id, let status): "\(id) is \(status) already; nothing was written"
    case .authorityRefused(let reason):
      "the authority refused it (\(reason)); nothing was written but the ledger"
    case .relayMarksNotHeld(let superseded, let marks):
      "the authority refused it (invalid_grant): \(superseded) carries the relay marks "
        + "\(marks.joined(separator: ", ")), which this grant cannot hold, and a replacement never drops a mark; "
        + "clear them in a roster change first, or issue a grant that can hold them; no token was issued"
    case .approvalUnfinished(let id):
      "the approval of request \(id) stopped before it was wholly written; run "
        + "`cerebryte-dev enrollment approve --request \(id)` again to finish it; nothing was changed"
    case .malformedApproval(let path):
      "\(path) is not an unfinished approval this version reads; nothing was changed"
    case .invalidClockReset:
      "a reset's node is a roster id, its mark 0 to 2^53 - 1, and its reason 1 to 256 printable ASCII characters; "
        + "nothing was written"
    case .noRelay(let version):
      "no_relay: roster \(version) names no relay, so no relay admission record has an audience; add a `relay` "
        + "record to a later roster first; nothing was written"
    case .invalidRelayAdmissionLifetime(let lifetime):
      "a relay admission record is valid for 1 to \(RelayAdmission.maximumLifetime) s, not \(lifetime); nothing was "
        + "written"
    case .notADevelopmentRoster(let path, let reason):
      "\(path) is not a roster of this development fleet (\(reason)): cerebryte-dev signs only under development "
        + "trust, for a roster its development key signed; nothing was written"
    case .relayAdmissionSignedThisSecond(let path):
      "\(path) holds a relay admission record of this roster signed this second, and another would be "
        + "admission_conflict; sign again in a second; nothing was written"
    }
  }
}

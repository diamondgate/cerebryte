import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** A development fleet: rosters and checkpoints signed by the development key
/// alone, which only a node whose `fleet-trust.json` is in development mode accepts. Never part of a release.
enum DevelopmentFleet {
  static let keyFileName = "development-signing-key"
  static let rosterLifetime: Int64 = 3600
  static let checkpointLifetime: Int64 = 600

  /// What `fleet init` wrote, by path.
  struct Initialized: Equatable {
    let fleetID: UUID
    let document: String
    let roster: String
    let checkpoint: String
    let submitterKey: String
    let trust: String
  }

  /// Creates the development key in `fleetDirectory` (mode 0600), the development submitter's key beside it, a
  /// version 1 roster document with the built-in roles, throwaway vault-node and console public keys and the
  /// submitter, the roster signed, its checkpoint, and `fleet-trust.json` in the coordinator's state directory. Refuses, before writing anything, if any of them exists or the state
  /// directory, or the fleet directory if it exists, is not owner-only; takes back what it wrote if a later
  /// step fails.
  static func initialize(
    fleetDirectory: String, coordinatorStateDirectory: String, at now: Int64
  ) throws -> Initialized {
    let fleetID = UUID()
    let keyPath = "\(fleetDirectory)/\(keyFileName)"
    let paths = Initialized(
      fleetID: fleetID, document: "\(fleetDirectory)/roster-1.json", roster: "\(fleetDirectory)/roster-1.cbo",
      checkpoint: "\(fleetDirectory)/checkpoint-1.cbo",
      submitterKey: "\(fleetDirectory)/\(submitterKeyFileName)",
      trust: FleetTrustFile.path(in: coordinatorStateDirectory))
    try OwnerOnlyPath.checkDirectory(coordinatorStateDirectory)
    if try exists(fleetDirectory) { try OwnerOnlyPath.checkDirectory(fleetDirectory) }
    for path in [paths.trust, keyPath, paths.submitterKey, paths.document, paths.roster, paths.checkpoint]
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
      let submitter = try submitterKeyFile.create(at: paths.submitterKey)
      written.append(paths.submitterKey)
      let body = try encoded(try genesis(fleetID: fleetID, submitter: submitter.publicKey))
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
  /// 1, into `output`, holding the enrollment lock: approval and status changes write the next roster too.
  static func signRosterFile(
    fleetDirectory: String, document: String, previous: String?, output: String, at now: Int64
  ) throws {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      let signed = try signRoster(
        try Data(contentsOf: URL(fileURLWithPath: document)),
        previous: try previous.map { try Data(contentsOf: URL(fileURLWithPath: $0)) },
        key: try loadKey(fleetDirectory: fleetDirectory), at: now)
      try writeNew(signed, to: output)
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
    key: SoftwareCompositeSigningKey, at now: Int64
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: now, expiresAt: now + lifetime, epoch: epoch,
      rosterVersion: rosterVersion, signer: .developmentKey, audience: RosterVerifier.audience)
    return try SignedObject.sign(header: header, body: body, signers: [.identity(.developmentKey, key)])
      .encoded
  }

  private static func document(of roster: Data) throws -> RosterDocument {
    try StrictJSONBody.decode(RosterDocument.self, from: try SignedObject(parsing: roster).body)
  }

  /// Version 1: the built-in roles; a vault node and a console, each with throwaway public keys whose private halves
  /// are discarded, since under development trust the development key signs everything that follows; and the
  /// development submitter.
  private static func genesis(fleetID: UUID, submitter: CompositePublicKey) throws -> RosterDocument {
    let software = KeyProtection(mldsa: .software, ecdsa: .software)
    func throwaway() throws -> RosterPublicKey {
      RosterPublicKey(
        publicKey: try SoftwareCompositeSigningKey().publicKey.rawRepresentation, protection: software)
    }
    return RosterDocument(
      fleetID: fleetID, version: 1, previousHash: nil, epoch: 1, minimumEngineVersion: "0.1.0",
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
        developmentSubmitter(submitter),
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
  case noSubmitterKey(String)
  case submitterNotListed(rosterVersion: UInt64)
  case submitterKeyNotListed(rosterVersion: UInt64)
  case noRoster(String)
  case misnamedRoster(String)
  case invalidJob(String)
  case invalidJobID(String)
  case malformedDirectoryReply
  case notSealed(SealingError)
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
  case identityRevoked(String)
  case statusUnchanged(String, String)
  case authorityRefused(String)
  case approvalUnfinished(String)
  case malformedApproval(String)

  var description: String {
    switch self {
    case .cannotCreate(let path): "cannot create \(path)"
    case .exists(let path): "\(path) exists already; nothing was written"
    case .unreadable(let path, let code): "cannot look up \(path): \(String(cString: strerror(code)))"
    case .noKey(let path): "no development key at \(path); run `cerebryte-dev fleet init` first"
    case .noSubmitterKey(let path):
      "no development submitter key at \(path); `cerebryte-dev fleet init` creates it with the fleet"
    case .submitterNotListed(let version):
      "the newest signed roster (version \(version)) does not list \(DevelopmentFleet.submitterID)"
    case .submitterKeyNotListed(let version):
      "the newest signed roster (version \(version)) does not list the key in "
        + "\(DevelopmentFleet.submitterKeyFileName) for \(DevelopmentFleet.submitterID)"
    case .noRoster(let directory): "no signed roster (roster-<version>.cbo) in \(directory)"
    case .misnamedRoster(let path): "\(path) holds another roster version than its name says"
    case .invalidJob(let detail): "a worker would refuse this job: \(detail)"
    case .invalidJobID(let id): "\(id) is not a job id: 64 lowercase hex digits"
    case .malformedDirectoryReply: "the directory reply is not the JSON `POST /directory` answers"
    case .notSealed(.noRecipients):
      "no node may run this job and holds a valid prekey in the directory reply; nothing was signed, and a job "
        + "is never sent in cleartext"
    case .notSealed(let error): "the payload could not be sealed (\(error.rawValue)); nothing was signed"
    case .coordinatorNotLoopback(let address):
      "\(address) is not a loopback coordinator: --send reaches only a loopback address literal, such as "
        + "http://127.0.0.1 or http://[::1], with a port"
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
    case .identityRevoked(let id):
      "\(id) is revoked, which is final: enroll a new id instead; nothing was written"
    case .statusUnchanged(let id, let status): "\(id) is \(status) already; nothing was written"
    case .authorityRefused(let reason):
      "the authority refused it (\(reason)); nothing was written but the ledger"
    case .approvalUnfinished(let id):
      "the approval of request \(id) stopped before it was wholly written; run "
        + "`cerebryte-dev enrollment approve --request \(id)` again to finish it; nothing was changed"
    case .malformedApproval(let path):
      "\(path) is not an unfinished approval this version reads; nothing was changed"
    }
  }
}

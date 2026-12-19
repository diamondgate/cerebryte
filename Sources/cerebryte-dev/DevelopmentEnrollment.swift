import CerebryteEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** The development fleet's enrollment authority: the development key issues tokens
/// and approves enrollments into the next roster (docs/spec/enrollment.md). What it remembers lives in the fleet
/// directory, all owner-only: the ledger, the prekeys it published with their private halves, and an append-only
/// record of what it did that holds no token and no fingerprint word. One command uses them at a time.
extension DevelopmentFleet {
  static let ledgerFileName = "enrollment-ledger.json"
  static let lockFileName = "enrollment.lock"
  static let prekeyDirectoryName = "enrollment-prekeys"
  static let recordFileName = "enrollment-record.jsonl"
  static let prekeyKeyFile = TaggedKeyFile<PrekeyPrivateKey>(
    tag: Data("cerebryte-development-enrollment-prekey-v1\n".utf8))
  /// A new prekey is published once the newest has less than this left, so a token issued now outlives it by far.
  static let prekeyRenewal: Int64 = 86_400
  static let ledgerLimit = 16 << 20
  private static let prekeyObjectLimit = 64 << 10

  /// The fleet's authority as one command uses it: restored from the fleet directory, with the chain of signed
  /// rosters from version 1, each verified from the development key.
  struct DevelopmentAuthority {
    let fleetDirectory: String
    let authority: EnrollmentAuthority
    let chain: [VerifiedRoster]
    let clock: any WallClock

    var head: VerifiedRoster { chain[chain.count - 1] }
    var now: Int64 { wholeSeconds(clock.now()) }

    /// Stores the ledger as it stands, whole or not at all.
    func storeLedger() throws {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      try replaceOwnerOnly("\(fleetDirectory)/\(ledgerFileName)", with: try encoder.encode(authority.ledger))
    }

    /// Appends `event`, with `details` and the time, to the record.
    func record(_ event: String, _ details: [String: String]) throws {
      var line = details
      line["event"] = event
      line["at"] = "\(now)"
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      try appendOwnerOnly("\(fleetDirectory)/\(recordFileName)", line: try encoder.encode(line))
    }
  }

  /// Runs `body` with the authority restored from `fleetDirectory`, holding the directory's enrollment lock: one
  /// ledger has one writer, or two runs could each spend one token. Prekeys past their expiry are deleted, since
  /// they open nothing, and tokens past theirs are swept with the requests under them. A refusal by the authority
  /// is answered as ``DevelopmentFleetError/authorityRefused(_:)`` with its reason.
  static func withAuthority<T>(
    fleetDirectory: String, clock: any WallClock, _ body: (DevelopmentAuthority) throws -> T
  ) throws -> T {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      try withAuthorityLocked(fleetDirectory: fleetDirectory, clock: clock, body)
    }
  }

  /// Runs `body` holding the fleet directory's enrollment lock, which every command that writes the ledger or the
  /// next roster takes, or refuses if another run holds it.
  static func withEnrollmentLock<T>(fleetDirectory: String, _ body: () throws -> T) throws -> T {
    try OwnerOnlyPath.checkDirectory(fleetDirectory)
    let lock = try lockExclusively("\(fleetDirectory)/\(lockFileName)")
    defer { close(lock) }
    return try body()
  }

  private static func withAuthorityLocked<T>(
    fleetDirectory: String, clock: any WallClock, _ body: (DevelopmentAuthority) throws -> T
  ) throws -> T {
    let key = try loadKey(fleetDirectory: fleetDirectory)
    let chain = try verifiedChain(in: fleetDirectory, key: key)
    let trust = FleetTrust(
      fleetID: chain[0].document.fleetID, rosters: .insecureDevelopment(developmentKey: key.publicKey))
    let authority = try EnrollmentAuthority(
      trust: trust, signer: .development(key), clock: clock, ledger: try storedLedger(in: fleetDirectory))
    let restored = DevelopmentAuthority(
      fleetDirectory: fleetDirectory, authority: authority, chain: chain, clock: clock)
    for held in try heldPrekeys(in: fleetDirectory, at: restored.now) {
      try authority.restorePrekey(held.key, published: held.object)
    }
    _ = authority.sweep()
    do {
      return try body(restored)
    } catch let refusal as EnrollmentAuthorityError {
      throw DevelopmentFleetError.authorityRefused(refusal.reason)
    }
  }

  /// Every signed roster in `fleetDirectory` from version 1, each verified as the successor of the one before from
  /// the development key, as a node verifies its stored chain: every check but the clock's.
  static func verifiedChain(in fleetDirectory: String, key: SoftwareCompositeSigningKey) throws
    -> [VerifiedRoster]
  {
    let latest = try latestRoster(in: fleetDirectory).document
    let verifier = FleetTrust(
      fleetID: latest.fleetID, rosters: .insecureDevelopment(developmentKey: key.publicKey)
    ).rosterVerifier(clock: SystemWallClock(), replayStore: InMemoryReplayStore())
    var chain: [VerifiedRoster] = []
    for version in 1...latest.version {
      let signed = try Data(contentsOf: URL(fileURLWithPath: "\(fleetDirectory)/roster-\(version).cbo"))
      chain.append(try verifier.reverify(signed, current: chain.last))
    }
    return chain
  }

  private static func storedLedger(in fleetDirectory: String) throws -> EnrollmentLedger {
    let path = "\(fleetDirectory)/\(ledgerFileName)"
    guard try exists(path) else { return EnrollmentLedger() }
    guard let contents = try OwnerOnlyPath.contents(of: path, limit: ledgerLimit),
      let ledger = try? JSONDecoder().decode(EnrollmentLedger.self, from: contents)
    else { throw DevelopmentFleetError.malformedLedger(path) }
    return ledger
  }

  // MARK: Prekeys

  /// The authority's newest prekey: its `enrollment-prekey`, where it is, and whether this run published it.
  struct AuthorityPrekeyFile: Equatable {
    let path: String
    let object: Data
    let isNew: Bool
  }

  /// A prekey kept in `enrollment-prekeys/`: its object in `<name>.cbo` and its private half in `<name>.key`.
  private struct HeldPrekey {
    let path: String
    let object: Data
    let header: SignedObjectHeader
    let key: PrekeyPrivateKey
  }

  /// The newest prekey, or a new one when it has less than ``prekeyRenewal`` left, its private half kept before its
  /// object is written beside it.
  static func currentPrekey(_ restored: DevelopmentAuthority) throws -> AuthorityPrekeyFile {
    let held = try heldPrekeys(in: restored.fleetDirectory, at: restored.now)
    if let newest = held.max(by: { $0.header.expiresAt < $1.header.expiresAt }),
      newest.header.expiresAt - restored.now > prekeyRenewal
    {
      return AuthorityPrekeyFile(path: newest.path, object: newest.object, isNew: false)
    }
    let name = "\(restored.fleetDirectory)/\(prekeyDirectoryName)/\(UUID().uuidString.lowercased())"
    let key = try prekeyKeyFile.create(at: "\(name).key")
    let object = try restored.authority.publishPrekey(key, current: restored.head)
    try OwnerOnlyPath.writeNew("\(name).cbo", contents: object)
    let header = try SignedObject(parsing: object).header
    try restored.record(
      "prekey_published",
      ["prekey_id": header.uniqueID.uuidString.lowercased(), "expires_at": "\(header.expiresAt)"])
    return AuthorityPrekeyFile(path: "\(name).cbo", object: object, isNew: true)
  }

  /// Every prekey in `enrollment-prekeys/` still open at `now`. Deletes what opens nothing: a prekey past its
  /// expiry, and a private half whose object was never written.
  private static func heldPrekeys(in fleetDirectory: String, at now: Int64) throws -> [HeldPrekey] {
    let directory = "\(fleetDirectory)/\(prekeyDirectoryName)"
    try OwnerOnlyPath.ensureDirectory(directory)
    var held: [HeldPrekey] = []
    for file in try FileManager.default.contentsOfDirectory(atPath: directory).sorted() {
      guard let match = file.wholeMatch(of: /([0-9a-f-]{36})\.key/) else { continue }
      let name = "\(directory)/\(match.1)"
      guard try exists("\(name).cbo") else {
        try removeIfPresent("\(name).key")
        continue
      }
      guard let object = try OwnerOnlyPath.contents(of: "\(name).cbo", limit: prekeyObjectLimit),
        let header = try? SignedObject(parsing: object).header
      else { throw DevelopmentFleetError.malformedPrekey("\(name).cbo") }
      guard now <= header.expiresAt else {
        try removeIfPresent("\(name).cbo")
        try removeIfPresent("\(name).key")
        continue
      }
      held.append(
        HeldPrekey(
          path: "\(name).cbo", object: object, header: header, key: try prekeyKeyFile.load(at: "\(name).key"))
      )
    }
    return held
  }

  // MARK: Tokens

  /// What `enrollment token` made.
  struct IssuedToken {
    /// A secret until it is used: shown once, never written.
    let bundle: EnrollmentBundle
    /// The token's signed `enrollment-token`, for `PUT /enrollment/tokens/{tokenId}`, and where it is.
    let announced: Data
    let announcement: String
    let prekey: AuthorityPrekeyFile
  }

  /// Publishes the authority's prekey if it needs a new one, issues a token for `grant` under the chain, and writes
  /// the token's announcement, `enrollment-token-<token id>.cbo`.
  static func issueToken(
    fleetDirectory: String, grant: EnrollmentGrant, addressHint: String, clock: any WallClock
  ) throws -> IssuedToken {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      let prekey = try currentPrekey(restored)
      let bundle = try restored.authority.issue(grant, addressHint: addressHint, chain: restored.chain)
      try restored.storeLedger()
      let tokenID = bundle.token.id.uuidString.lowercased()
      let announced = try restored.authority.announce(bundle.token.id, current: restored.head)
      let announcement = "\(fleetDirectory)/enrollment-token-\(tokenID).cbo"
      try writeNew(announced, to: announcement)
      try restored.record(
        "token_issued",
        [
          "token_id": tokenID, "id": grant.id, "kind": grant.kind.rawValue,
          "supersedes": grant.supersedes ?? "none", "roster_version": "\(restored.head.rosterVersion)",
        ])
      return IssuedToken(bundle: bundle, announced: announced, announcement: announcement, prekey: prekey)
    }
  }

  /// The authority's newest prekey, published now if it needs a new one.
  static func ensurePrekey(fleetDirectory: String, clock: any WallClock) throws -> AuthorityPrekeyFile {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { try currentPrekey($0) }
  }

  // MARK: Requests

  /// A signed `enrollment-pending`, for `POST /enrollment/requests/pending`.
  static func signPendingRequest(fleetDirectory: String, clock: any WallClock) throws -> Data {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      try restored.authority.pendingRequest(current: restored.head)
    }
  }

  /// A request the coordinator offered that this run refused.
  struct RefusedRequest: Equatable {
    let requestID: UUID?
    let reason: String
  }

  /// Takes in the requests in `answer`, the JSON `POST /enrollment/requests/pending` answers, other than those the
  /// ledger holds already; stores the ledger after each, whether it was taken in or refused; and answers the
  /// refusals and every request pending.
  static func receiveRequests(
    fleetDirectory: String, answer: Data, clock: any WallClock
  ) throws -> (refused: [RefusedRequest], pending: [PendingApproval]) {
    let envelopes = try pendingEnvelopes(answer)
    return try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      var refused: [RefusedRequest] = []
      for envelope in envelopes {
        let requestID = try? EnrollmentEnvelope(parsing: envelope).requestID
        if let requestID, restored.authority.holds(requestID) { continue }
        let result = Result { () throws(EnrollmentAuthorityError) in
          try restored.authority.receive(envelope, chain: restored.chain)
        }
        try restored.storeLedger()
        switch result {
        case .success(let pending):
          try restored.record("request_received", received(pending))
        case .failure(let error):
          let id = requestID?.uuidString.lowercased() ?? "none"
          try restored.record("request_refused", ["request_id": id, "reason": error.reason])
          refused.append(RefusedRequest(requestID: requestID, reason: error.reason))
        }
      }
      return (refused, restored.authority.pendingApprovals)
    }
  }

  /// The requests the ledger holds pending, without asking the coordinator.
  static func pendingApprovals(fleetDirectory: String, clock: any WallClock) throws -> [PendingApproval] {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { $0.authority.pendingApprovals }
  }

  private static func pendingEnvelopes(_ answer: Data) throws -> [Data] {
    guard let parsed = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
      let encoded = parsed["requests"] as? [String]
    else { throw DevelopmentFleetError.malformedPendingReply }
    return try encoded.map { text in
      guard let envelope = Data(base64Encoded: text) else {
        throw DevelopmentFleetError.malformedPendingReply
      }
      return envelope
    }
  }

  private static func received(_ pending: PendingApproval) -> [String: String] {
    let protection = pending.claim.identityKey.protection
    return [
      "request_id": pending.requestID.uuidString.lowercased(), "id": pending.claim.id,
      "identity_key": "\(protection.mldsa.rawValue)/\(protection.ecdsa.rawValue)",
      "confirmation": pending.claim.confirmation == .localConsole ? "at_console" : "remote",
    ]
  }

  // MARK: Approval

  /// What `enrollment approve` wrote, by path, to publish in this order.
  struct Approved: Equatable {
    let roster: String
    let checkpoint: String
    let response: String
    let rosterVersion: UInt64
  }

  /// Approves the pending request `requestID` as its token granted, once `typedWords` are the last two groups the
  /// device shows, and writes the next roster, `roster-<version>.cbo`, its checkpoint, `checkpoint-<version>.cbo`,
  /// and the response, `enrollment-response-<request id>.cbo`. The words are compared and never kept. A refusal
  /// writes nothing but the ledger, which counts wrong words; a failure to store the ledger takes the files back.
  static func approve(
    fleetDirectory: String, requestID: UUID, typedWords: String, clock: any WallClock
  ) throws -> Approved {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      let id = requestID.uuidString.lowercased()
      guard let pending = restored.authority.pendingApprovals.first(where: { $0.requestID == requestID })
      else {
        throw DevelopmentFleetError.notPending(id)
      }
      let version = restored.head.rosterVersion + 1
      let approved = Approved(
        roster: "\(fleetDirectory)/roster-\(version).cbo",
        checkpoint: "\(fleetDirectory)/checkpoint-\(version).cbo",
        response: "\(fleetDirectory)/enrollment-response-\(id).cbo", rosterVersion: version)
      for path in [approved.roster, approved.checkpoint, approved.response] where try exists(path) {
        throw DevelopmentFleetError.exists(path)
      }
      let result = Result { () throws(EnrollmentAuthorityError) in
        try restored.authority.approve(
          requestID, typedWords: typedWords, grant: pending.grant, chain: restored.chain)
      }
      switch result {
      case .success(let approval):
        try keep(approval, at: approved, storing: restored)
      case .failure(let error):
        try restored.storeLedger()
        try restored.record("approval_refused", ["request_id": id, "reason": error.reason])
        throw error
      }
      try restored.record(
        "request_approved", ["request_id": id, "id": pending.claim.id, "roster_version": "\(version)"])
      return approved
    }
  }

  /// Writes what `approval` made, then the ledger; takes the files back if a step fails, so the request stays
  /// pending and the run can be repeated.
  private static func keep(
    _ approval: EnrollmentApproval, at approved: Approved, storing restored: DevelopmentAuthority
  ) throws {
    var written: [String] = []
    do {
      for (contents, path) in [
        (approval.roster.encoded, approved.roster), (approval.checkpoint, approved.checkpoint),
        (approval.response, approved.response),
      ] {
        try writeNew(contents, to: path)
        written.append(path)
      }
      try restored.storeLedger()
    } catch {
      for path in written.reversed() { unlink(path) }
      throw error
    }
  }

  /// Denies the pending request `requestID`. Nothing is sent: the device gives up once its token has closed.
  static func deny(fleetDirectory: String, requestID: UUID, clock: any WallClock) throws {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      try restored.authority.deny(requestID)
      try restored.storeLedger()
      try restored.record("request_denied", ["request_id": requestID.uuidString.lowercased()])
    }
  }

  // MARK: Owner-only files

  /// Takes the lock at `path`, a file created mode 0600 if missing, or refuses if another run holds it. Answers the
  /// descriptor to close, which releases it.
  private static func lockExclusively(_ path: String) throws -> Int32 {
    let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw DevelopmentFleetError.unreadable(path, errno: errno) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      close(descriptor)
      if code == EWOULDBLOCK { throw DevelopmentFleetError.enrollmentBusy(path) }
      throw DevelopmentFleetError.unreadable(path, errno: code)
    }
    return descriptor
  }

  /// Replaces the file at `path` with `contents`, mode 0600, whole or not at all: written beside it, then renamed
  /// over it.
  private static func replaceOwnerOnly(_ path: String, with contents: Data) throws {
    let aside = "\(path).new"
    try removeIfPresent(aside)
    try OwnerOnlyPath.writeNew(aside, contents: contents)
    guard rename(aside, path) == 0 else {
      let code = errno
      unlink(aside)
      throw DevelopmentFleetError.unreadable(path, errno: code)
    }
    try syncDirectory(containing: path)
  }

  /// Appends `line` and a newline to the file at `path`, created mode 0600 if missing, and refused unless it is a
  /// regular file of ours closed to others.
  private static func appendOwnerOnly(_ path: String, line: Data) throws {
    let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw DevelopmentFleetError.unreadable(path, errno: errno) }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
      info.st_mode & 0o077 == 0
    else { throw DevelopmentFleetError.notOwnerOnly(path) }
    let bytes = line + Data("\n".utf8)
    let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    guard written == bytes.count, fsync(descriptor) == 0 else {
      throw DevelopmentFleetError.unreadable(path, errno: errno)
    }
  }

  private static func removeIfPresent(_ path: String) throws {
    guard unlink(path) == 0 || errno == ENOENT else {
      throw DevelopmentFleetError.unreadable(path, errno: errno)
    }
  }

  private static func syncDirectory(containing path: String) throws {
    let directory = String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)])
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else { throw DevelopmentFleetError.unreadable(directory, errno: errno) }
    defer { close(descriptor) }
    guard fsync(descriptor) == 0 else { throw DevelopmentFleetError.unreadable(directory, errno: errno) }
  }
}

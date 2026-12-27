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
  static let approvalFileName = "enrollment-approval.json"
  static let prekeyKeyFile = TaggedKeyFile<PrekeyPrivateKey>(
    tag: Data("cerebryte-development-enrollment-prekey-v1\n".utf8))
  /// A new prekey is published once the newest has less than this left, so a token issued now outlives it by far.
  static let prekeyRenewal: Int64 = 86_400
  static let ledgerLimit = 16 << 20
  /// The ledger, a roster, its checkpoint, a response and a relay admission record, base64-encoded.
  private static let approvalLimit = 2 * ledgerLimit + 8 << 20
  private static let prekeyObjectLimit = 64 << 10

  /// The fleet's authority as one command uses it: restored from the fleet directory, with the chain of signed
  /// rosters from version 1, each verified from the development key.
  struct DevelopmentAuthority {
    let fleetDirectory: String
    let authority: EnrollmentAuthority
    let chain: [VerifiedRoster]
    let clock: any VerifyingClock & SigningClock

    var head: VerifiedRoster { chain[chain.count - 1] }
    var now: Int64 { wholeSeconds(clock.now()) }

    /// Stores the ledger as it stands, whole or not at all.
    func storeLedger() throws {
      try replaceOwnerOnly("\(fleetDirectory)/\(ledgerFileName)", with: try encodedLedger())
    }

    func encodedLedger() throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      return try encoder.encode(authority.ledger)
    }

    /// Appends `event`, with `details` and the time, to the record.
    func record(_ event: String, _ details: [String: String]) throws {
      try appendRecord(recordLine(event, details), in: fleetDirectory)
    }

    func recordLine(_ event: String, _ details: [String: String]) -> [String: String] {
      var line = details
      line["event"] = event
      line["at"] = "\(now)"
      return line
    }
  }

  private static func appendRecord(_ line: [String: String], in fleetDirectory: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    try appendOwnerOnly("\(fleetDirectory)/\(recordFileName)", line: try encoder.encode(line))
  }

  /// Runs `body` with the authority restored from `fleetDirectory`, holding the directory's enrollment lock: one
  /// ledger has one writer, or two runs could each spend one token. Prekeys past their expiry are deleted, since
  /// they open nothing, and tokens past theirs are swept with the requests under them, as are refusals past theirs.
  /// A refusal by the authority is answered as ``DevelopmentFleetError/authorityRefused(_:)`` with its reason. The
  /// ledger keeps at most `maximumRefusals` refusals.
  static func withAuthority<T>(
    fleetDirectory: String, maximumRefusals: Int = EnrollmentAuthority.defaultMaximumRefusals,
    clock: any VerifyingClock & SigningClock, _ body: (DevelopmentAuthority) throws -> T
  ) throws -> T {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      try withAuthorityLocked(
        fleetDirectory: fleetDirectory, maximumRefusals: maximumRefusals, clock: clock, body)
    }
  }

  /// Runs `body` holding the fleet directory's enrollment lock, which every command that writes the ledger or the
  /// next roster takes, or refuses if another run holds it, or while an approval is unfinished: the next roster is
  /// that approval's.
  static func withEnrollmentLock<T>(fleetDirectory: String, _ body: () throws -> T) throws -> T {
    try withLock(fleetDirectory: fleetDirectory) {
      if let unfinished = try unfinishedApproval(in: fleetDirectory) {
        throw DevelopmentFleetError.approvalUnfinished(unfinished.requestID.uuidString.lowercased())
      }
      return try body()
    }
  }

  private static func withLock<T>(fleetDirectory: String, _ body: () throws -> T) throws -> T {
    try OwnerOnlyPath.checkDirectory(fleetDirectory)
    let lock = try lockExclusively("\(fleetDirectory)/\(lockFileName)")
    defer { close(lock) }
    return try body()
  }

  private static func withAuthorityLocked<T>(
    fleetDirectory: String, maximumRefusals: Int = EnrollmentAuthority.defaultMaximumRefusals,
    clock: any VerifyingClock & SigningClock,
    _ body: (DevelopmentAuthority) throws -> T
  ) throws -> T {
    let key = try loadKey(fleetDirectory: fleetDirectory)
    let chain = try verifiedChain(in: fleetDirectory, key: key)
    let trust = FleetTrust(
      fleetID: chain[0].document.fleetID, rosters: .insecureDevelopment(developmentKey: key.publicKey))
    let authority = try EnrollmentAuthority(
      trust: trust, signer: .development(key), clock: clock, ledger: try storedLedger(in: fleetDirectory),
      maximumRefusals: maximumRefusals)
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
    ).rosterVerifier(clock: UnguardedSystemClock(), replayStore: InMemoryReplayStore())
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

  /// The newest prekey, or a new one when it has less than ``prekeyRenewal`` left, its private half kept, and the
  /// ledger that notes it published stored, before its object is written beside it.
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
    // Noted as published no later than its object is written: a run stopped between them leaves a private half
    // alone, which the next run deletes, never an object the ledger does not know was published.
    try restored.storeLedger()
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
    fleetDirectory: String, grant: EnrollmentGrant, addressHint: String,
    clock: any VerifyingClock & SigningClock
  ) throws -> IssuedToken {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      let prekey = try currentPrekey(restored)
      let bundle: EnrollmentBundle
      do {
        bundle = try restored.authority.issue(grant, addressHint: addressHint, chain: restored.chain)
      } catch EnrollmentAuthorityError.invalidGrant {
        let unheld = grant.relayMarksItCannotHold(carriedIn: restored.head.document)
        guard let superseded = grant.supersedes, !unheld.isEmpty else {
          throw EnrollmentAuthorityError.invalidGrant
        }
        throw DevelopmentFleetError.relayMarksNotHeld(superseded: superseded, marks: unheld.map(\.rawValue))
      }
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
  static func ensurePrekey(fleetDirectory: String, clock: any VerifyingClock & SigningClock) throws
    -> AuthorityPrekeyFile
  {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { try currentPrekey($0) }
  }

  // MARK: Requests

  /// A signed `enrollment-pending`, for `POST /enrollment/requests/pending`.
  static func signPendingRequest(fleetDirectory: String, clock: any VerifyingClock & SigningClock) throws
    -> Data
  {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      try restored.authority.pendingRequest(current: restored.head)
    }
  }

  /// A request the coordinator offered that this run refused.
  struct RefusedRequest: Equatable {
    let requestID: UUID?
    let reason: String
    /// The id the request's token was issued for, when the ledger holds that token.
    let tokenGrantID: String?
  }

  /// Takes in the requests in `answer`, the JSON `POST /enrollment/requests/pending` answers, other than those the
  /// ledger holds or keeps a refusal of already, so that each is refused and recorded once; records each, then stores
  /// the ledger, whether it was taken in or refused; and answers the refusals, the refusals dropped from the ledger past
  /// `maximumRefusals`, each recorded before the ledger without it is stored, and every request pending.
  static func receiveRequests(
    fleetDirectory: String, answer: Data, maximumRefusals: Int = EnrollmentAuthority.defaultMaximumRefusals,
    clock: any VerifyingClock & SigningClock
  ) throws -> (refused: [RefusedRequest], droppedRefusals: Int, pending: [PendingApproval]) {
    let envelopes = try pendingEnvelopes(answer)
    return try withAuthority(fleetDirectory: fleetDirectory, maximumRefusals: maximumRefusals, clock: clock) {
      restored in
      var refused: [RefusedRequest] = []
      var recordedDrops = 0
      for envelope in envelopes {
        let parsed = try? EnrollmentEnvelope(parsing: envelope)
        let requestID = parsed?.requestID
        if let requestID, restored.authority.holds(requestID) { continue }
        if restored.authority.hasRefused(envelope) { continue }
        let result = Result { () throws(EnrollmentAuthorityError) in
          try restored.authority.receive(envelope, chain: restored.chain)
        }
        // The record lines go before the ledger that keeps the outcome and any refusals dropped: a run stopped
        // between them leaves the request to be taken in or refused again by the next, which records it again,
        // never a silent loss.
        switch result {
        case .success(let pending):
          try restored.record("request_received", received(pending))
        case .failure(let error):
          let id = requestID?.uuidString.lowercased() ?? "none"
          let grantID = parsed.flatMap { restored.authority.grant(ofToken: $0.tokenID)?.id }
          var line = ["request_id": id, "reason": error.reason]
          line["id"] = grantID
          try restored.record("request_refused", line)
          refused.append(RefusedRequest(requestID: requestID, reason: error.reason, tokenGrantID: grantID))
        }
        let dropped = restored.authority.refusalsDropped
        if dropped > recordedDrops {
          try restored.record(
            "refusals_dropped", ["count": "\(dropped - recordedDrops)", "maximum": "\(maximumRefusals)"])
          recordedDrops = dropped
        }
        try restored.storeLedger()
      }
      return (refused, recordedDrops, restored.authority.pendingApprovals)
    }
  }

  /// The requests the ledger holds pending, without asking the coordinator.
  static func pendingApprovals(fleetDirectory: String, clock: any VerifyingClock & SigningClock) throws
    -> [PendingApproval]
  {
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
    let requestID: UUID
    let roster: String
    let checkpoint: String
    let response: String
    /// The relay admission record of the roster, when it names a relay.
    let relayAdmission: String?
    let rosterVersion: UInt64
    /// Whether this run finished an approval an earlier run decided.
    let resumed: Bool
    /// The relay marks the roster gives the identity approved: those of the identity it supersedes, if any. Set
    /// only by ``DevelopmentFleet/approve(fleetDirectory:requestID:typedWords:clock:)``.
    var relay: [RelayUse] = []
  }

  /// An approval decided and not yet wholly written: everything it writes, kept whole in `enrollment-approval.json`
  /// before any of it, so a run that stops partway is finished as decided, never decided again.
  struct UnfinishedApproval: Codable, Equatable {
    let requestID: UUID
    let rosterVersion: UInt64
    let roster: Data
    let checkpoint: Data
    let response: Data
    /// The relay admission record of the roster, when it names a relay. Absent from an approval an earlier version
    /// kept, which then writes none.
    let relayAdmission: ApprovedRelayAdmission?
    /// The ledger as the approval left it, encoded.
    let ledger: Data
    /// The record's `request_approved` line.
    let record: [String: String]

    /// The relay marks the decided roster gives the identity the record names.
    func relayMarks() throws -> [RelayUse] {
      let document = try StrictJSONBody.decode(RosterDocument.self, from: SignedObject(parsing: roster).body)
      return document.identities.first { $0.id == record["id"] }?.relay ?? []
    }

    func paths(in fleetDirectory: String, resumed: Bool) -> Approved {
      approvedPaths(
        requestID: requestID, rosterVersion: rosterVersion, relayAdmissionIssuedAt: relayAdmission?.issuedAt,
        in: fleetDirectory, resumed: resumed)
    }
  }

  /// A relay admission record an approval signed, and the second it was issued at, which names its file.
  struct ApprovedRelayAdmission: Codable, Equatable {
    let issuedAt: Int64
    let object: Data
  }

  private static func approvedPaths(
    requestID: UUID, rosterVersion: UInt64, relayAdmissionIssuedAt: Int64?, in fleetDirectory: String,
    resumed: Bool
  ) -> Approved {
    Approved(
      requestID: requestID, roster: "\(fleetDirectory)/roster-\(rosterVersion).cbo",
      checkpoint: "\(fleetDirectory)/checkpoint-\(rosterVersion).cbo",
      response: "\(fleetDirectory)/enrollment-response-\(requestID.uuidString.lowercased()).cbo",
      relayAdmission: relayAdmissionIssuedAt.map {
        relayAdmissionPath(fleetDirectory: fleetDirectory, rosterVersion: rosterVersion, issuedAt: $0)
      }, rosterVersion: rosterVersion, resumed: resumed)
  }

  /// Approves the pending request `requestID` as its token granted, once `typedWords` are the last two groups the
  /// device shows, and writes the next roster, `roster-<version>.cbo`, its checkpoint, `checkpoint-<version>.cbo`,
  /// and the response, `enrollment-response-<request id>.cbo`; when the roster names a relay, also its relay admission
  /// record, `relay-admission-<version>-<issued at>.cbo`. The words are compared and never kept. A refusal
  /// writes nothing but the ledger, which counts wrong words.
  ///
  /// The approval is kept whole before any of it is written. If a run stops after that, running this again for the
  /// same request finishes it without asking for the words; every other command refuses until then.
  static func approve(
    fleetDirectory: String, requestID: UUID, typedWords: () throws -> String,
    clock: any VerifyingClock & SigningClock
  ) throws -> Approved {
    try withLock(fleetDirectory: fleetDirectory) {
      let decided: UnfinishedApproval
      let resumed: Bool
      if let unfinished = try unfinishedApproval(in: fleetDirectory) {
        guard unfinished.requestID == requestID else {
          throw DevelopmentFleetError.approvalUnfinished(unfinished.requestID.uuidString.lowercased())
        }
        (decided, resumed) = (unfinished, true)
      } else {
        decided = try withAuthorityLocked(fleetDirectory: fleetDirectory, clock: clock) { restored in
          try recordApproval(restored, requestID: requestID, typedWords: try typedWords())
        }
        resumed = false
      }
      for step in approvalSteps(decided, in: fleetDirectory, resumed: resumed) { try step() }
      var approved = decided.paths(in: fleetDirectory, resumed: resumed)
      approved.relay = try decided.relayMarks()
      return approved
    }
  }

  /// Decides the approval of `requestID` and keeps it whole, as ``UnfinishedApproval``, writing nothing else; or
  /// stores the ledger, which counts wrong words, and records the refusal.
  static func recordApproval(
    _ restored: DevelopmentAuthority, requestID: UUID, typedWords: String
  ) throws -> UnfinishedApproval {
    let fleetDirectory = restored.fleetDirectory
    let id = requestID.uuidString.lowercased()
    guard let pending = restored.authority.pendingApprovals.first(where: { $0.requestID == requestID }) else {
      throw DevelopmentFleetError.notPending(id)
    }
    let version = restored.head.rosterVersion + 1
    let paths = approvedPaths(
      requestID: requestID, rosterVersion: version, relayAdmissionIssuedAt: nil, in: fleetDirectory,
      resumed: false)
    for path in [paths.roster, paths.checkpoint, paths.response] where try exists(path) {
      throw DevelopmentFleetError.exists(path)
    }
    let result = Result { () throws(EnrollmentAuthorityError) in
      try restored.authority.approve(
        requestID, typedWords: typedWords, grant: pending.grant, chain: restored.chain)
    }
    switch result {
    case .success(let approval):
      // Adopting the roster drops the record a holder had, so one of it is signed with it. Its file is named by the
      // second it is issued at, so it is checked only now; nothing of the approval is kept yet.
      let now = restored.now
      let relayAdmission = try approval.roster.document.relay.map { _ in
        ApprovedRelayAdmission(
          issuedAt: now,
          object: try signRelayAdmission(
            of: approval.roster.document, key: try loadKey(fleetDirectory: fleetDirectory), at: now))
      }
      if let path = approvedPaths(
        requestID: requestID, rosterVersion: version, relayAdmissionIssuedAt: relayAdmission?.issuedAt,
        in: fleetDirectory, resumed: false
      ).relayAdmission, try exists(path) {
        throw DevelopmentFleetError.exists(path)
      }
      let decided = UnfinishedApproval(
        requestID: requestID, rosterVersion: version, roster: approval.roster.encoded,
        checkpoint: approval.checkpoint, response: approval.response, relayAdmission: relayAdmission,
        ledger: try restored.encodedLedger(),
        record: restored.recordLine(
          "request_approved", ["request_id": id, "id": pending.claim.id, "roster_version": "\(version)"]))
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      try replaceOwnerOnly("\(fleetDirectory)/\(approvalFileName)", with: try encoder.encode(decided))
      return decided
    case .failure(let error):
      try restored.storeLedger()
      try restored.record("approval_refused", ["request_id": id, "reason": error.reason])
      throw error
    }
  }

  /// Each step of writing out `decided`, in order: the roster, the checkpoint, the relay admission record if any,
  /// the response, the ledger, the record line, then the end of the unfinished approval. Each may be run again after
  /// a stop: a file already written as decided
  /// is kept, one written otherwise refused. The record line is marked `resumed` when a later run writes it.
  static func approvalSteps(
    _ decided: UnfinishedApproval, in fleetDirectory: String, resumed: Bool
  ) -> [() throws -> Void] {
    let paths = decided.paths(in: fleetDirectory, resumed: resumed)
    var line = decided.record
    if resumed { line["resumed"] = "true" }
    let record = line
    let approvalPath = "\(fleetDirectory)/\(approvalFileName)"
    var relayAdmission: [() throws -> Void] = []
    if let record = decided.relayAdmission, let path = paths.relayAdmission {
      relayAdmission = [{ try writeOnce(record.object, to: path) }]
    }
    return [
      { try writeOnce(decided.roster, to: paths.roster) },
      { try writeOnce(decided.checkpoint, to: paths.checkpoint) },
    ] + relayAdmission + [
      { try writeOnce(decided.response, to: paths.response) },
      { try replaceOwnerOnly("\(fleetDirectory)/\(ledgerFileName)", with: decided.ledger) },
      { try appendRecord(record, in: fleetDirectory) },
      {
        try removeIfPresent(approvalPath)
        try syncDirectory(containing: approvalPath)
      },
    ]
  }

  private static func unfinishedApproval(in fleetDirectory: String) throws -> UnfinishedApproval? {
    let path = "\(fleetDirectory)/\(approvalFileName)"
    guard try exists(path) else { return nil }
    guard let contents = try OwnerOnlyPath.contents(of: path, limit: approvalLimit),
      let decided = try? JSONDecoder().decode(UnfinishedApproval.self, from: contents)
    else { throw DevelopmentFleetError.malformedApproval(path) }
    return decided
  }

  /// Writes `contents` to `path` unless it holds them already; refuses a file there that holds anything else.
  private static func writeOnce(_ contents: Data, to path: String) throws {
    if try exists(path) {
      guard (try? Data(contentsOf: URL(fileURLWithPath: path))) == contents else {
        throw DevelopmentFleetError.exists(path)
      }
      return
    }
    try writeNew(contents, to: path)
  }

  /// Denies the pending request `requestID`. Nothing is sent: the device gives up once the coordinator no longer
  /// holds the request.
  static func deny(fleetDirectory: String, requestID: UUID, clock: any VerifyingClock & SigningClock) throws {
    try withAuthority(fleetDirectory: fleetDirectory, clock: clock) { restored in
      try restored.authority.deny(requestID)
      try restored.storeLedger()
      try restored.record("request_denied", ["request_id": requestID.uuidString.lowercased()])
    }
  }

  // MARK: Owner-only files

  /// Takes the lock at `path`, a file created mode 0600 if missing, or refuses if another run holds it. Answers the
  /// descriptor to close, which releases it. It is a record lock, which belongs to this process: a process forked
  /// from it has no part in it, where a `flock` lock lasts as long as any copy of its descriptor, such as one held
  /// by a child that has forked and not yet executed.
  /// Being the process's own, it does not keep two callers in one process apart, and closing any other descriptor
  /// for this file releases it: each command takes it once and opens the file nowhere else.
  private static func lockExclusively(_ path: String) throws -> Int32 {
    let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw DevelopmentFleetError.unreadable(path, errno: errno) }
    var whole = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
    guard fcntl(descriptor, F_SETLK, &whole) == 0 else {
      let code = errno
      close(descriptor)
      if code == EAGAIN || code == EACCES { throw DevelopmentFleetError.enrollmentBusy(path) }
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

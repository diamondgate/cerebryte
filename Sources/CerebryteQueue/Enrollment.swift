import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

// Enrollment routing (docs/spec/enrollment.md, "Routing"): the coordinator stores and forwards the enrollment
// messages between a device and the authority. It opens none of them and decides nothing: the device checks what it
// is served against its bundle and reply key, and the authority checks each request against its own ledger.

/// The enrollment authority's key and the newest valid `enrollment-prekey` the coordinator holds for it.
public struct EnrollmentAuthorityKey: Equatable, Sendable {
  /// The authority's identity public key, RFC 10073 encoding: a vault node's from the current roster, or the
  /// development key from the fleet trust.
  public let identityKey: Data
  /// The signed `enrollment-prekey`, exact bytes.
  public let prekey: Data
}

/// A token's request slot: open until its announcement expires.
public struct EnrollmentSlot: Equatable, Sendable {
  public let tokenID: UUID
  /// Unix seconds: the last second a request is taken under it.
  public let expiresAt: Int64
  /// False when the slot was open already.
  public let opened: Bool
}

/// What sending an enrollment request did.
public struct EnrollmentReceipt: Equatable, Sendable {
  public let tokenID: UUID
  public let requestID: UUID
  /// False when the same envelope was held already.
  public let received: Bool
}

/// A request held for the authority.
public struct HeldEnrollmentRequest: Equatable, Sendable {
  public let requestID: UUID
  public let tokenID: UUID
  /// The envelope, exact bytes.
  public let envelope: Data
  /// Unix seconds.
  public let receivedAt: Int64
  /// Unix seconds: its slot's expiry, after which the authority approves nothing under it.
  public let expiresAt: Int64
  /// The signed `enrollment-response`, once stored.
  public let response: Data?
  /// Unix seconds: the response's own expiry.
  public let responseExpiresAt: Int64?
}

/// What storing a response did.
public struct EnrollmentResponseStorage: Equatable, Sendable {
  public let requestID: UUID
  /// False when the same response was held already.
  public let stored: Bool
}

/// Where a device's response is.
public enum EnrollmentResponseState: Equatable, Sendable {
  /// The request is held and has no response yet.
  case waiting
  /// The signed `enrollment-response`, exact bytes.
  case ready(Data)
}

/// An object the enrollment authority signed that passed every check except replay recording.
struct CheckedAuthorityRequest<Body: Sendable>: Sendable {
  let encoded: Data
  /// Nil when the object was already recorded: a repeat.
  let checked: CheckedObject?
  let verifier: SignedObjectVerifier
  let object: SignedObject
  let body: Body
  let trust: RosterHolder.Trust

  var isRepeat: Bool { checked == nil }

  /// Records the object against replay inside the caller's transaction, as ``CheckedRequest/commit(in:)`` does. Nil
  /// when a copy was recorded first.
  func commit(in connection: Connection) throws(QueueRejection) -> VerifiedObject? {
    guard let checked else { return nil }
    do {
      return try verifier.commit(checked) { key, retainUntil, now in
        try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: now, in: connection)
      }
    } catch .replayed {
      return nil
    } catch {
      throw .object(error)
    }
  }
}

extension FleetTrust {
  /// The development key, under development trust.
  var developmentKey: CompositePublicKey? {
    if case .insecureDevelopment(let key) = rosters { return key }
    return nil
  }
}

extension RequestGate {
  /// Every check of an object only the enrollment authority signs, except replay recording: every signed-object
  /// check against the current roster, then one identity signature and no presence signature, by a vault node of
  /// that roster or, under development trust, by the development key, as a checkpoint is signed; then the strict body.
  func checkAuthority<Body: Codable & Sendable>(
    _ encoded: Data, as type: ObjectType, body: Body.Type, audience: String, maximumLifetime: Int64
  ) throws(QueueRejection) -> CheckedAuthorityRequest<Body> {
    guard let trust = roster.current else { throw .rosterUnavailable }
    let current = trust.roster
    let developmentKey = roster.fleet.developmentKey
    let signers = AuthoritySigners(roster: current, developmentKey: developmentKey)
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: current.document.fleetID, audiences: [audience],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [type: maximumLifetime]),
      clock: clock, replayStore: replayStore)
    let checked: CheckedObject?
    let object: SignedObject
    do {
      do {
        let result = try verifier.check(
          encoded, expecting: type, signers: signers, highestEpochSeen: trust.highestEpochSeen)
        checked = result
        object = result.object
      } catch .replayed {
        checked = nil
        object = try verifier.checkRepeat(
          encoded, expecting: type, signers: signers, highestEpochSeen: trust.highestEpochSeen
        ).object
      }
    } catch {
      throw .object(error)
    }
    guard object.header.presenceSigner == nil else { throw .signersNotAuthorized }
    switch (object.header.signer, developmentKey) {
    case (.developmentKey, .some): break
    case (.rosterKey(let id), nil) where current.document.vaultNodes.contains(id): break
    default: throw .signersNotAuthorized
    }
    let decoded: Body
    do {
      decoded = try StrictJSONBody.decode(Body.self, from: object.body)
    } catch {
      throw .body(error)
    }
    return CheckedAuthorityRequest(
      encoded: encoded, checked: checked, verifier: verifier, object: object, body: decoded, trust: trust)
  }
}

extension JobQueue {
  /// Seconds between two `enrollment_without_token` alerts, and between two `enrollment_request_refused` lines for
  /// one reason.
  public static let defaultEnrollmentLogWindow: Int64 = 900
  /// From a minute, so a flood still costs a count rather than a line each, to a day, so a probe is still seen
  /// daily.
  public static let enrollmentLogWindowRange: ClosedRange<Int64> = 60...86_400

  // MARK: Authority prekey

  /// Holds the authority's signed `enrollment-prekey` if it is the newest the coordinator has, and answers the one
  /// held. It must be the authority's alone and pass every check a device applies under the key the roster or the
  /// fleet trust gives its signer. Every enrollment operation the authority signs comes outside a session, where
  /// `admission` bounds the checks of its signatures, both of them here.
  public nonisolated func publishEnrollmentPrekey(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> HeldPrekey {
    let check = { [gate] () throws(QueueRejection) -> CheckedAuthorityRequest<EnrollmentPrekeyBody> in
      let request = try gate.checkAuthority(
        encoded, as: .enrollmentPrekey, body: EnrollmentPrekeyBody.self, audience: AuthorityPrekey.audience,
        maximumLifetime: AuthorityPrekey.maximumLifetime)
      guard
        let key = Self.authorityKey(
          of: request.object.header.signer, under: request.trust.roster, gate.roster.fleet,
          at: wholeSeconds(gate.clock.now()))
      else { throw .signersNotAuthorized }
      do throws(AuthorityRejection) {
        _ = try AuthorityPrekey.verify(
          encoded, key: key, fleetID: gate.roster.fleet.fleetID, clock: gate.clock)
      } catch {
        throw .enrollmentPrekey(error)
      }
      return request
    }
    let request = try verifying(.publishEnrollmentPrekey, by: admission, check)
    return try await publishEnrollmentPrekey(request)
  }

  func publishEnrollmentPrekey(
    _ request: CheckedAuthorityRequest<EnrollmentPrekeyBody>
  ) throws(QueueRejection) -> HeldPrekey {
    try requireUnchanged(request.trust.roster, objectType: .enrollmentPrekey)
    let header = request.object.header
    guard let authority = AuthorityPrekey.recipientID(of: header.signer) else { throw .signersNotAuthorized }
    let published = HeldPrekey(
      node: authority, prekeyID: header.uniqueID, issuedAt: header.issuedAt, expiresAt: header.expiresAt,
      epoch: header.epoch, encoded: request.encoded)
    let keep = { (connection: Connection) throws -> HeldPrekey in
      if let held = try connection.enrollmentPrekey(), !published.isNewer(than: held) { return held }
      try connection.saveEnrollmentPrekey(published)
      return published
    }
    if let held = try accept(request, { connection in try keep(connection) }) { return held }
    return try write(keep)
  }

  /// The authority's key and the newest prekey held, while it is fresh, signed under the current epoch, and its
  /// signer still an authority of the current roster; nil otherwise.
  public func enrollmentAuthority() throws(QueueRejection) -> EnrollmentAuthorityKey? {
    guard let roster = gate.roster.current?.roster else { throw .rosterUnavailable }
    guard let held = try read({ try $0.enrollmentPrekey() }), held.isFresh(at: now),
      held.epoch >= roster.document.epoch,
      let object = try? SignedObject(parsing: held.encoded),
      let key = Self.authorityKey(of: object.header.signer, under: roster, gate.roster.fleet, at: now)
    else { return nil }
    return EnrollmentAuthorityKey(identityKey: key.rawRepresentation, prekey: held.encoded)
  }

  /// The identity key of `signer` as an enrollment authority under `roster`: the development key under development
  /// trust, or the identity key of an active vault node; nil for anyone else.
  static func authorityKey(
    of signer: SignerReference, under roster: VerifiedRoster, _ fleet: FleetTrust, at now: Int64
  ) -> CompositePublicKey? {
    switch (signer, fleet.developmentKey) {
    case (.developmentKey, let key?):
      return key
    case (.rosterKey(let id), nil):
      guard roster.document.vaultNodes.contains(id), isActive(id, in: roster, at: now) else { return nil }
      return roster.entry(for: signer)?.identityKey
    default:
      return nil
    }
  }

  /// Records an authority's object against replay and makes its change in one transaction, noting an acceptance
  /// under the development key, as ``accept(_:_:)`` does. Nil when a copy was recorded first.
  func accept<Body, T: Sendable>(
    _ request: CheckedAuthorityRequest<Body>, _ change: (Connection) throws -> T
  ) throws(QueueRejection) -> T? {
    let now = self.now
    return try write { connection -> T? in
      guard let verified = try request.commit(in: connection) else { return nil }
      if verified.acceptedUnderDevelopmentKey {
        try connection.recordDevelopmentKeyAcceptance(
          signer: Self.developmentKeySigner, uniqueID: request.object.header.uniqueID.bytes,
          objectType: request.object.header.objectType, at: now)
      }
      return try change(connection)
    }
  }

  // MARK: Tokens

  /// Opens the request slot an `enrollment-token` announces, for `tokenID`, until the announcement expires; a slot
  /// open already is answered as it is. `admission` bounds the check of its signatures.
  public nonisolated func openEnrollmentToken(
    _ encoded: Data, tokenID: UUID, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> EnrollmentSlot {
    let check = { [gate] () throws(QueueRejection) -> CheckedAuthorityRequest<EnrollmentTokenBody> in
      try gate.checkAuthority(
        encoded, as: .enrollmentToken, body: EnrollmentTokenBody.self, audience: EnrollmentRouting.audience,
        maximumLifetime: EnrollmentRouting.tokenLifetime)
    }
    let request = try verifying(.openEnrollmentToken, by: admission, check)
    guard request.body.tokenID == tokenID else { throw .pathBodyMismatch }
    return try await openEnrollmentToken(request)
  }

  func openEnrollmentToken(
    _ request: CheckedAuthorityRequest<EnrollmentTokenBody>
  ) throws(QueueRejection) -> EnrollmentSlot {
    try requireUnchanged(request.trust.roster, objectType: .enrollmentToken)
    let tokenID = request.body.tokenID
    let now = self.now
    let open = { (connection: Connection) throws -> EnrollmentSlot in
      if let expiresAt = try connection.enrollmentSlot(tokenID) {
        return EnrollmentSlot(tokenID: tokenID, expiresAt: expiresAt, opened: false)
      }
      let expiresAt = request.object.header.expiresAt
      try connection.openEnrollmentSlot(tokenID, at: now, expiresAt: expiresAt)
      return EnrollmentSlot(tokenID: tokenID, expiresAt: expiresAt, opened: true)
    }
    if let slot = try accept(request, { connection in try open(connection) }) { return slot }
    guard let expiresAt = try read({ try $0.enrollmentSlot(tokenID) }) else { throw .object(.replayed) }
    return EnrollmentSlot(tokenID: tokenID, expiresAt: expiresAt, opened: false)
  }

  // MARK: Requests

  /// Holds a device's enrollment envelope for the authority, under its token id's open slot, once per slot. The
  /// same envelope again is answered as before while the request is held, even once its slot has closed. Every
  /// attempt is counted, and one under a token id with no open slot raises `enrollment_without_token`, at most once
  /// per window. Only a request to be held takes a write transaction.
  public func submitEnrollmentRequest(_ encoded: Data) throws(QueueRejection) -> EnrollmentReceipt {
    do throws(QueueRejection) {
      let receipt = try receiveEnrollmentRequest(encoded)
      metrics.increment(
        MetricCatalog.enrollmentAttemptsTotal,
        labels: [LabelValue(receipt.received ? EnrollmentResult.received : .repeated)])
      return receipt
    } catch {
      metrics.increment(
        MetricCatalog.enrollmentAttemptsTotal, labels: [LabelValue(EnrollmentResult.refused)])
      throw error
    }
  }

  /// Whether a request refused for `reason` is to be logged now: the count of those refused for it and not logged
  /// since the last, or nil when this one is not logged.
  public nonisolated func enrollmentRefusalToLog(_ reason: String) -> Int? {
    let now = wholeSeconds(gate.clock.now())
    return enrollmentReports.withLock { $0.admit("refused \(reason)", at: now) }
  }

  /// What the stored state answers for a request, or that it is to be held under a slot open until `slotExpiresAt`.
  private enum RequestDisposition {
    case answered(Result<EnrollmentReceipt, QueueRejection>)
    case hold(slotExpiresAt: Int64)
  }

  private func receiveEnrollmentRequest(_ encoded: Data) throws(QueueRejection) -> EnrollmentReceipt {
    let envelope: EnrollmentEnvelope
    do {
      envelope = try EnrollmentEnvelope(parsing: encoded)
    } catch {
      throw .enrollmentRequest(error)
    }
    let now = self.now
    let receipt = EnrollmentReceipt(tokenID: envelope.tokenID, requestID: envelope.requestID, received: true)
    let outcome: Result<EnrollmentReceipt, QueueRejection>
    switch try read({ connection in try Self.disposition(of: envelope, encoded, at: now, in: connection) }) {
    case .answered(let answer):
      outcome = answer
    case .hold:
      outcome = try write { connection -> Result<EnrollmentReceipt, QueueRejection> in
        switch try Self.disposition(of: envelope, encoded, at: now, in: connection) {
        case .answered(let answer):
          return answer
        case .hold(let slotExpiresAt):
          try connection.insertEnrollmentRequest(
            envelope.requestID, tokenID: envelope.tokenID, envelope: encoded, at: now,
            expiresAt: slotExpiresAt)
          return .success(receipt)
        }
      }
    }
    if case .failure(.tokenNotOpen) = outcome,
      let suppressed = enrollmentReports.withLock({ $0.admit("enrollment_without_token", at: now) })
    {
      alerts(
        .enrollmentWithoutToken(tokenID: envelope.tokenID.uuidString.lowercased(), suppressed: suppressed))
    }
    return try outcome.get()
  }

  /// A request held first, so a device resending after its slot closed gets its answer; then the slot. A request id
  /// no longer held but not yet swept is still taken, so another envelope under it is a conflicting resubmission.
  private static func disposition(
    of envelope: EnrollmentEnvelope, _ encoded: Data, at now: Int64, in connection: Connection
  ) throws -> RequestDisposition {
    let stored = try connection.enrollmentRequest(envelope.requestID)
    if let held = stored, isHeld(held, at: now) {
      guard held.envelope == encoded else { return .answered(.failure(.conflictingResubmission)) }
      return .answered(
        .success(EnrollmentReceipt(tokenID: envelope.tokenID, requestID: envelope.requestID, received: false))
      )
    }
    guard let open = try connection.enrollmentSlot(envelope.tokenID), now <= open else {
      return .answered(.failure(.tokenNotOpen))
    }
    guard try !connection.enrollmentSlotIsUsed(envelope.tokenID) else {
      return .answered(.failure(.tokenUsed))
    }
    guard stored == nil else { return .answered(.failure(.conflictingResubmission)) }
    return .hold(slotExpiresAt: open)
  }

  /// Answers an `enrollment-pending` with every request held whose slot has not expired and that has no response
  /// yet, oldest first. The object is recorded against replay. `admission` bounds the check of its signatures.
  public nonisolated func pendingEnrollmentRequests(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> [HeldEnrollmentRequest] {
    let check = { [gate] () throws(QueueRejection) -> CheckedAuthorityRequest<EnrollmentPendingBody> in
      try gate.checkAuthority(
        encoded, as: .enrollmentPending, body: EnrollmentPendingBody.self,
        audience: EnrollmentRouting.audience, maximumLifetime: EnrollmentRouting.pendingLifetime)
    }
    let request = try verifying(.listPendingEnrollmentRequests, by: admission, check)
    return try await pendingEnrollmentRequests(request)
  }

  func pendingEnrollmentRequests(
    _ request: CheckedAuthorityRequest<EnrollmentPendingBody>
  ) throws(QueueRejection) -> [HeldEnrollmentRequest] {
    try requireUnchanged(request.trust.roster, objectType: .enrollmentPending)
    guard !request.isRepeat else { throw .object(.replayed) }
    let now = self.now
    guard
      let pending = try accept(request, { connection in try connection.pendingEnrollmentRequests(at: now) })
    else { throw .object(.replayed) }
    return pending
  }

  /// Requests held with no response, whose slot has not expired: `enrollment_pending`.
  public func pendingEnrollmentCount() throws(QueueRejection) -> Int {
    let now = self.now
    return try read { try $0.pendingEnrollmentRequests(at: now).count }
  }

  // MARK: Responses

  /// Holds the authority's signed `enrollment-response` for the request it names, `requestID`, until it expires.
  /// `admission` bounds the check of its signatures.
  public nonisolated func storeEnrollmentResponse(
    _ encoded: Data, requestID: UUID, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> EnrollmentResponseStorage {
    let check = { [gate] () throws(QueueRejection) -> CheckedAuthorityRequest<EnrollmentResponseBody> in
      try gate.checkAuthority(
        encoded, as: .enrollmentResponse, body: EnrollmentResponseBody.self,
        audience: EnrollmentResponse.audience,
        maximumLifetime: EnrollmentResponse.maximumLifetime)
    }
    let request = try verifying(.storeEnrollmentResponse, by: admission, check)
    guard request.body.requestID == requestID else { throw .pathBodyMismatch }
    return try await storeEnrollmentResponse(request)
  }

  func storeEnrollmentResponse(
    _ request: CheckedAuthorityRequest<EnrollmentResponseBody>
  ) throws(QueueRejection) -> EnrollmentResponseStorage {
    try requireUnchanged(request.trust.roster, objectType: .enrollmentResponse)
    let requestID = request.body.requestID
    let now = self.now
    let store = { (connection: Connection) throws -> EnrollmentResponseStorage in
      guard let held = try connection.enrollmentRequest(requestID), Self.isHeld(held, at: now) else {
        throw QueueRejection.notFound
      }
      if let response = held.response {
        guard response == request.encoded else { throw QueueRejection.conflictingResubmission }
        return EnrollmentResponseStorage(requestID: requestID, stored: false)
      }
      try connection.storeEnrollmentResponse(
        requestID, response: request.encoded, expiresAt: request.object.header.expiresAt)
      return EnrollmentResponseStorage(requestID: requestID, stored: true)
    }
    if let storage = try accept(request, { connection in try store(connection) }) { return storage }
    let repeated = try read { connection in try connection.enrollmentRequest(requestID) }
    guard repeated?.response == request.encoded else { throw .object(.replayed) }
    return EnrollmentResponseStorage(requestID: requestID, stored: false)
  }

  /// The response to `requestID` for its device, or that it is not there yet; `not_found` for a request not held.
  public func enrollmentResponse(_ requestID: UUID) throws(QueueRejection) -> EnrollmentResponseState {
    let now = self.now
    guard let held = try read({ try $0.enrollmentRequest(requestID) }), Self.isHeld(held, at: now) else {
      throw .notFound
    }
    return held.response.map(EnrollmentResponseState.ready) ?? .waiting
  }

  /// Whether `request` is still held at `now`: until its slot's expiry and the clock tolerance, so a response the
  /// authority signed at the slot's last second still arrives, or, once it has a response, until that response's.
  static func isHeld(_ request: HeldEnrollmentRequest, at now: Int64) -> Bool {
    now <= SignedObjectHeader.lastFreshSecond(expiringAt: request.responseExpiresAt ?? request.expiresAt)
  }
}

extension Connection {
  func enrollmentPrekey() throws -> HeldPrekey? {
    try row(
      "SELECT authority, prekey_id, issued_at, expires_at, epoch, object FROM enrollment_prekey WHERE slot = 1",
      [], heldEnrollmentPrekey)
  }

  func saveEnrollmentPrekey(_ prekey: HeldPrekey) throws {
    try run(
      """
      INSERT INTO enrollment_prekey (slot, authority, prekey_id, issued_at, expires_at, epoch, object)
      VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT (slot) DO UPDATE SET authority = ?1, prekey_id = ?2, issued_at = ?3, expires_at = ?4,
        epoch = ?5, object = ?6
      """,
      .text(prekey.node), .blob(prekey.prekeyID.bytes), .integer(prekey.issuedAt), .integer(prekey.expiresAt),
      .integer(Int64(clamping: prekey.epoch)), .blob(prekey.encoded))
  }

  private func heldEnrollmentPrekey(_ row: Row) throws -> HeldPrekey {
    guard let id = UUID(exactly: try row.blob(1)) else { throw CorruptRow() }
    return HeldPrekey(
      node: try row.text(0), prekeyID: id, issuedAt: try row.integer(2), expiresAt: try row.integer(3),
      epoch: UInt64(clamping: try row.integer(4)), encoded: try row.blob(5))
  }

  /// The expiry of `tokenID`'s slot, if one was opened and not yet swept.
  func enrollmentSlot(_ tokenID: UUID) throws -> Int64? {
    try row(
      "SELECT expires_at FROM enrollment_tokens WHERE token_id = ?1", [.blob(tokenID.bytes)]
    ) { try $0.integer(0) }
  }

  func openEnrollmentSlot(_ tokenID: UUID, at now: Int64, expiresAt: Int64) throws {
    try run(
      "INSERT INTO enrollment_tokens (token_id, opened_at, expires_at) VALUES (?1, ?2, ?3)",
      .blob(tokenID.bytes), .integer(now), .integer(expiresAt))
  }

  func enrollmentSlotIsUsed(_ tokenID: UUID) throws -> Bool {
    try row("SELECT 1 FROM enrollment_requests WHERE token_id = ?1", [.blob(tokenID.bytes)]) { _ in true }
      ?? false
  }

  func insertEnrollmentRequest(
    _ requestID: UUID, tokenID: UUID, envelope: Data, at now: Int64, expiresAt: Int64
  ) throws {
    try run(
      """
      INSERT INTO enrollment_requests (request_id, token_id, envelope, received_at, expires_at)
      VALUES (?1, ?2, ?3, ?4, ?5)
      """,
      .blob(requestID.bytes), .blob(tokenID.bytes), .blob(envelope), .integer(now), .integer(expiresAt))
  }

  func enrollmentRequest(_ requestID: UUID) throws -> HeldEnrollmentRequest? {
    try row(
      """
      SELECT request_id, token_id, envelope, received_at, expires_at, response, response_expires_at
      FROM enrollment_requests WHERE request_id = ?1
      """, [.blob(requestID.bytes)], heldEnrollmentRequest)
  }

  /// Requests with no response whose slot has not expired at `now`, oldest first.
  func pendingEnrollmentRequests(at now: Int64) throws -> [HeldEnrollmentRequest] {
    try rows(
      """
      SELECT request_id, token_id, envelope, received_at, expires_at, response, response_expires_at
      FROM enrollment_requests WHERE response IS NULL AND expires_at >= ?1 ORDER BY received_at, request_id
      """, [.integer(now)], heldEnrollmentRequest)
  }

  func storeEnrollmentResponse(_ requestID: UUID, response: Data, expiresAt: Int64) throws {
    try run(
      "UPDATE enrollment_requests SET response = ?2, response_expires_at = ?3 WHERE request_id = ?1",
      .blob(requestID.bytes), .blob(response), .integer(expiresAt))
  }

  /// Deletes what is past its time at `now`: slots past their expiry; requests past their slot's expiry and the clock
  /// tolerance, or past their response's once they have one; the authority's prekey past its expiry and the
  /// tolerance.
  func sweepEnrollment(at now: Int64) throws {
    let tolerance = SignedObjectVerifier.clockTolerance
    try run("DELETE FROM enrollment_tokens WHERE expires_at < ?1", .integer(now))
    try run(
      "DELETE FROM enrollment_requests WHERE coalesce(response_expires_at, expires_at) + ?2 < ?1",
      .integer(now), .integer(tolerance))
    try run("DELETE FROM enrollment_prekey WHERE expires_at + ?2 < ?1", .integer(now), .integer(tolerance))
  }

  private func heldEnrollmentRequest(_ row: Row) throws -> HeldEnrollmentRequest {
    guard let requestID = UUID(exactly: try row.blob(0)), let tokenID = UUID(exactly: try row.blob(1)) else {
      throw CorruptRow()
    }
    return HeldEnrollmentRequest(
      requestID: requestID, tokenID: tokenID, envelope: try row.blob(2), receivedAt: try row.integer(3),
      expiresAt: try row.integer(4), response: try row.optionalBlob(5),
      responseExpiresAt: try row.optionalInteger(6))
  }
}

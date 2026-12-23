import CerebryteEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Enrollment routing (docs/spec/enrollment.md, "Routing"): the coordinator holds the authority's prekey, the slots
// its token announcements open, each request a device sends under one, and the response, and opens none of them.

/// A queue and the fleet's enrollment authority.
private struct Routing {
  let harness: Harness
  let scene: EnrollmentScene

  /// A queue holding the fleet's genesis roster as published, so the rosters approvals write can follow it.
  init(trust: Fleet.Trust = .development) async throws {
    harness = try Harness(trust: trust, published: false)
    scene = try EnrollmentScene(fleet: harness.fleet)
    _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  }

  var queue: JobQueue { harness.queue }
  var fleet: Fleet { harness.fleet }

  /// A token announced to the queue, and a device's request under it.
  func announcedRequest(
    _ grant: EnrollmentGrant = EnrollmentScene.nodeGrant()
  ) async throws -> (bundle: EnrollmentBundle, pending: PendingEnrollment, replyKey: PrekeyPrivateKey) {
    let (bundle, announcement) = try scene.issue(grant)
    _ = try await queue.openEnrollmentToken(announcement, tokenID: bundle.token.id)
    let (pending, replyKey) = try scene.device(bundle, id: grant.id)
    return (bundle, pending, replyKey)
  }

  /// The authority's approval of `pending`, with the roster that adds the device published first, as the authority
  /// publishes it before the response.
  func approve(
    _ pending: PendingEnrollment, grant: EnrollmentGrant = EnrollmentScene.nodeGrant()
  ) async throws -> EnrollmentApproval {
    let approval = try scene.approve(pending, grant: grant)
    _ = try await queue.publishRoster(approval.roster.encoded)
    return approval
  }

  /// `type` signed by `signer` for the coordinator, with `body`.
  func signed(_ type: ObjectType, _ body: some Encodable, by signer: String) throws -> Data {
    try fleet.sign(
      type, body: JSONEncoder().encode(body), by: signer,
      audience: type == .enrollmentPrekey || type == .enrollmentResponse ? "enrollment" : "coordinator")
  }
}

@Test(.timeLimit(.minutes(1))) func theAuthoritysPrekeyIsServedWithItsKey() async throws {
  for trust in [Fleet.Trust.production, .development] {
    let routing = try await Routing(trust: trust)
    #expect(try await routing.queue.enrollmentAuthority() == nil)
    let held = try await routing.queue.publishEnrollmentPrekey(routing.scene.prekeyObject)
    #expect(held.encoded == routing.scene.prekeyObject)
    let served = try #require(try await routing.queue.enrollmentAuthority())
    #expect(served.prekey == routing.scene.prekeyObject)
    #expect(served.identityKey == routing.scene.authorityKey.rawRepresentation)
    // What is served passes the device's checks against a bundle of the authority's.
    let (bundle, _) = try routing.scene.issue()
    _ = try AuthorityPrekey.check(
      served.prekey, authorityKey: served.identityKey, bundle: bundle, clock: routing.fleet.clock)
  }
}

/// The newest prekey is held, by the order submitters apply to node prekeys, so the order they arrive in never
/// matters; the same one again is answered with what is held. Once it expires it is served no more, and the sweep
/// drops it.
@Test(.timeLimit(.minutes(1))) func theNewestPrekeyIsHeldUntilItExpires() async throws {
  let routing = try await Routing()
  let older = routing.scene.prekeyObject
  routing.fleet.clock.advance(by: 10)
  let newer = try routing.scene.authority.publishPrekey(
    PrekeyPrivateKey(), lifetime: 600, current: routing.fleet.roster)
  #expect(try await routing.queue.publishEnrollmentPrekey(newer).encoded == newer)
  #expect(try await routing.queue.publishEnrollmentPrekey(older).encoded == newer)
  #expect(try await routing.queue.publishEnrollmentPrekey(newer).encoded == newer)
  #expect(try await routing.queue.enrollmentAuthority()?.prekey == newer)
  routing.fleet.clock.advance(by: 600 + 120 + 1)
  #expect(try await routing.queue.enrollmentAuthority() == nil)
  try await routing.queue.sweep()
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_prekey") == 0)
}

/// Only the authority signs what the coordinator routes for it: one identity signature, by a vault node of the
/// current roster or, under development trust, the development key. Anyone else is refused, before anything is held.
@Test(.timeLimit(.minutes(1))) func authorityObjectsFromAnyoneElseAreRefused() async throws {
  let routing = try await Routing(trust: .production)
  let tokenID = EnrollmentToken().id
  let token = EnrollmentTokenBody(tokenID: tokenID)
  let byNode = try routing.signed(.enrollmentToken, token, by: Fleet.mac)
  let byDevelopmentKey = try routing.fleet.signByDevelopmentKey(
    .enrollmentToken, body: JSONEncoder().encode(token))
  await expectRejection(.signersNotAuthorized) {
    try await routing.queue.openEnrollmentToken(byNode, tokenID: tokenID)
  }
  await expectRejection(.object(.developmentSignerNotAccepted)) {
    try await routing.queue.openEnrollmentToken(byDevelopmentKey, tokenID: tokenID)
  }
  // A vault node that holds a presence key still signs as the authority with its identity key alone.
  let vaultPresenceKey = try SoftwareCompositeSigningKey()
  let withVaultPresence = try routing.fleet.successor(of: routing.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.vault {
      document.identities[index].presenceKey = RosterPublicKey(
        publicKey: vaultPresenceKey.publicKey.rawRepresentation,
        protection: KeyProtection(mldsa: .software, ecdsa: .software))
    }
  }
  _ = try await routing.queue.publishRoster(withVaultPresence.encoded)
  let withPresence = try routing.fleet.sign(
    .enrollmentToken, body: JSONEncoder().encode(token), by: Fleet.vault, audience: "coordinator",
    rosterVersion: 2,
    presenceKey: vaultPresenceKey)
  await expectRejection(.signersNotAuthorized) {
    try await routing.queue.openEnrollmentToken(withPresence, tokenID: tokenID)
  }
  await expectRejection(.signersNotAuthorized) {
    try await routing.queue.pendingEnrollmentRequests(
      try routing.signed(.enrollmentPending, EnrollmentPendingBody(), by: Fleet.laptop))
  }
  let prekeyByNode = try routing.signed(
    .enrollmentPrekey,
    EnrollmentPrekeyBody(
      publicKey: PrekeyPrivateKey().publicKeyRepresentation, console: nil, consolePresenceKey: nil),
    by: Fleet.mac)
  await expectRejection(.signersNotAuthorized) {
    try await routing.queue.publishEnrollmentPrekey(prekeyByNode)
  }
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_tokens") == 0)
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_prekey") == 0)

  // Under development trust a vault node is no authority: the development key is.
  let development = try await Routing()
  let byVault = try development.signed(.enrollmentToken, token, by: Fleet.vault)
  await expectRejection(.signersNotAuthorized) {
    try await development.queue.openEnrollmentToken(byVault, tokenID: tokenID)
  }
}

/// Each authority object is checked for its own type, audience and lifetime.
@Test(.timeLimit(.minutes(1))) func authorityObjectsAreCheckedForTheirTypeAudienceAndLifetime() async throws {
  let routing = try await Routing()
  let tokenID = EnrollmentToken().id
  let body = try JSONEncoder().encode(EnrollmentTokenBody(tokenID: tokenID))
  let key = routing.fleet.developmentKey
  func token(audience: String = "coordinator", lifetime: Int64 = 600, type: ObjectType = .enrollmentToken)
    throws
    -> Data
  {
    let issued = routing.fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime, epoch: 1,
      rosterVersion: 1, signer: .developmentKey, audience: audience)
    return try SignedObject.sign(header: header, body: body, signers: [.identity(.developmentKey, key)])
      .encoded
  }
  await expectRejection(.object(.wrongAudience)) {
    try await routing.queue.openEnrollmentToken(try token(audience: "enrollment"), tokenID: tokenID)
  }
  await expectRejection(.object(.lifetimeTooLong)) {
    try await routing.queue.openEnrollmentToken(try token(lifetime: 601), tokenID: tokenID)
  }
  await expectRejection(.object(.unexpectedObjectType)) {
    try await routing.queue.openEnrollmentToken(try token(type: .enrollmentPending), tokenID: tokenID)
  }
  let slot = try await routing.queue.openEnrollmentToken(try token(), tokenID: tokenID)
  #expect(slot.opened && slot.expiresAt == routing.fleet.clock.unixSeconds + 600)
}

/// A prekey the coordinator is to serve passes every check a device makes under the authority's key.
@Test(.timeLimit(.minutes(1))) func aPrekeyADeviceWouldRefuseIsNotHeld() async throws {
  let routing = try await Routing()
  let key = try PrekeyPrivateKey().publicKeyRepresentation
  func prekey(_ body: EnrollmentPrekeyBody) throws -> Data {
    let encoded = try routing.fleet.signByDevelopmentKey(.enrollmentPrekey, body: JSONEncoder().encode(body))
    var header = try SignedObject(parsing: encoded).header
    header.audience = AuthorityPrekey.audience
    return try SignedObject.sign(
      header: header, body: JSONEncoder().encode(body),
      signers: [.identity(.developmentKey, routing.fleet.developmentKey)]
    ).encoded
  }
  let withConsole = try prekey(
    EnrollmentPrekeyBody(
      publicKey: key, console: Fleet.console,
      consolePresenceKey: routing.fleet.consolePresenceKey.publicKey.rawRepresentation))
  let shortKey = try prekey(
    EnrollmentPrekeyBody(publicKey: key.prefix(32), console: nil, consolePresenceKey: nil))
  await expectRejection(.enrollmentPrekey(.invalidConsole)) {
    try await routing.queue.publishEnrollmentPrekey(withConsole)
  }
  await expectRejection(.enrollmentPrekey(.invalidPublicKey)) {
    try await routing.queue.publishEnrollmentPrekey(shortKey)
  }
  // A prekey is addressed to devices, never to the coordinator.
  let toCoordinator = try routing.fleet.signByDevelopmentKey(
    .enrollmentPrekey,
    body: JSONEncoder().encode(EnrollmentPrekeyBody(publicKey: key, console: nil, consolePresenceKey: nil)))
  await expectRejection(.object(.wrongAudience)) {
    try await routing.queue.publishEnrollmentPrekey(toCoordinator)
  }
  #expect(try await routing.queue.enrollmentAuthority() == nil)
}

/// An announcement opens one slot for its token id until it expires; the same or another announcement of an open
/// slot answers it as it is; the path must name the body's token.
@Test(.timeLimit(.minutes(1))) func aTokenOpensOneSlotUntilItsAnnouncementExpires() async throws {
  let routing = try await Routing()
  let (bundle, announcement) = try routing.scene.issue()
  let tokenID = bundle.token.id
  await expectRejection(.pathBodyMismatch) {
    try await routing.queue.openEnrollmentToken(announcement, tokenID: EnrollmentToken().id)
  }
  let opened = try await routing.queue.openEnrollmentToken(announcement, tokenID: tokenID)
  #expect(opened == EnrollmentSlot(tokenID: tokenID, expiresAt: Fleet.start + 600, opened: true))
  let again = try await routing.queue.openEnrollmentToken(announcement, tokenID: tokenID)
  #expect(again == EnrollmentSlot(tokenID: tokenID, expiresAt: Fleet.start + 600, opened: false))
  routing.fleet.clock.advance(by: 30)
  let later = try routing.scene.authority.announce(tokenID, current: routing.fleet.roster)
  #expect(try await routing.queue.openEnrollmentToken(later, tokenID: tokenID).opened == false)
  routing.fleet.clock.advance(by: 600 + 120 - 30 + 1)
  await expectRejection(.object(.expired)) {
    try await routing.queue.openEnrollmentToken(later, tokenID: tokenID)
  }
}

/// A slot takes one request. The same envelope again is answered as before; another under the slot is
/// `token_used`; another under the same request id is a conflict; bytes that are no envelope are refused. Every
/// attempt is counted.
@Test(.timeLimit(.minutes(1))) func aSlotTakesOneRequest() async throws {
  let routing = try await Routing()
  let (bundle, pending, _) = try await routing.announcedRequest()
  let envelope = pending.envelope.encoded
  let first = try await routing.queue.submitEnrollmentRequest(envelope)
  #expect(first == EnrollmentReceipt(tokenID: bundle.token.id, requestID: pending.requestID, received: true))
  #expect(try await routing.queue.submitEnrollmentRequest(envelope).received == false)
  let (another, _) = try routing.scene.device(bundle)
  await expectRejection(.tokenUsed) {
    try await routing.queue.submitEnrollmentRequest(another.envelope.encoded)
  }
  var altered = envelope
  altered[altered.count - 1] ^= 1
  await expectRejection(.conflictingResubmission) { try await routing.queue.submitEnrollmentRequest(altered) }
  await expectRejection(.enrollmentRequest(.invalidRequest)) {
    try await routing.queue.submitEnrollmentRequest(envelope.dropLast())
  }
  #expect(
    routing.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [
      ["result": "received"]: 1, ["result": "repeated"]: 1, ["result": "refused"]: 3,
    ])
  #expect(try await routing.queue.pendingEnrollmentCount() == 1)
  #expect(routing.harness.alerts.everything.isEmpty)
}

/// A request under a token id with no open slot, never announced or expired, is refused and counted every time. It
/// raises `enrollment_without_token` at most once per window, whatever token id it names, with the count of those
/// not raised since the last.
@Test(.timeLimit(.minutes(1))) func aRequestWithNoOpenTokenIsRefusedAndRaisedOncePerWindow() async throws {
  let routing = try await Routing()
  let (unannounced, _) = try routing.scene.issue()
  let (pending, _) = try routing.scene.device(unannounced)
  for _ in 0..<3 {
    await expectRejection(.tokenNotOpen) {
      try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
    }
  }
  let (_, late, _) = try await routing.announcedRequest()
  routing.fleet.clock.advance(by: 601)
  await expectRejection(.tokenNotOpen) {
    try await routing.queue.submitEnrollmentRequest(late.envelope.encoded)
  }
  #expect(
    routing.harness.alerts.everything == [
      .enrollmentWithoutToken(tokenID: unannounced.token.id.uuidString.lowercased(), suppressed: 0)
    ])
  routing.fleet.clock.advance(by: TimeInterval(JobQueue.defaultEnrollmentLogWindow - 601 - 1))
  for _ in 0..<2 {
    let (guessed, _) = try routing.scene.device(routing.scene.issue().bundle)
    await expectRejection(.tokenNotOpen) {
      try await routing.queue.submitEnrollmentRequest(guessed.envelope.encoded)
    }
  }
  #expect(routing.harness.alerts.everything.count == 1)
  routing.fleet.clock.advance(by: 1)
  let (guessed, _) = try routing.scene.device(routing.scene.issue().bundle)
  await expectRejection(.tokenNotOpen) {
    try await routing.queue.submitEnrollmentRequest(guessed.envelope.encoded)
  }
  #expect(
    routing.harness.alerts.everything.last
      == .enrollmentWithoutToken(tokenID: guessed.envelope.tokenID.uuidString.lowercased(), suppressed: 5))
  #expect(routing.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [["result": "refused"]: 7])
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_requests") == 0)
}

/// A request the stored state already answers, a refusal or the same envelope again, takes no write transaction, so
/// requests under token ids no one announced cost the coordinator a read each.
@Test(.timeLimit(.minutes(1))) func aRequestAnsweredFromWhatIsHeldTakesNoWrite() async throws {
  let routing = try await Routing()
  let (_, pending, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  let (orphan, _) = try routing.scene.device(routing.scene.issue().bundle)
  // A transaction held open makes every write fail as the store being unavailable.
  try routing.harness.database.withConnection { try $0.execute("BEGIN") }
  await expectRejection(.tokenNotOpen) {
    try await routing.queue.submitEnrollmentRequest(orphan.envelope.encoded)
  }
  #expect(try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded).received == false)
  try routing.harness.database.withConnection { try $0.execute("ROLLBACK") }
}

/// The same envelope again is answered as before even once its slot has closed, while the request is still held, so
/// a device that resends after the slot is swept is not taken for one without a token.
@Test(.timeLimit(.minutes(1))) func aHeldRequestIsAnsweredAfterItsSlotCloses() async throws {
  let routing = try await Routing()
  let (_, pending, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  routing.fleet.clock.advance(by: 601)
  try await routing.queue.sweep()
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_tokens") == 0)
  #expect(try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded).received == false)
  #expect(
    routing.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [
      ["result": "received"]: 1, ["result": "repeated"]: 1,
    ])
  routing.fleet.clock.advance(by: TimeInterval(SignedObjectVerifier.clockTolerance))
  await expectRejection(.tokenNotOpen) {
    try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  }
}

/// The authority reads every request waiting, oldest first, each envelope exact; its request is recorded, so a
/// captured copy is answered no more. A request answered, or whose slot expired, waits no more.
@Test(.timeLimit(.minutes(1))) func theAuthorityReadsTheWaitingRequestsOldestFirst() async throws {
  for trust in [Fleet.Trust.production, .development] {
    let routing = try await Routing(trust: trust)
    let (_, first, _) = try await routing.announcedRequest(EnrollmentScene.nodeGrant(id: "mac-10"))
    _ = try await routing.queue.submitEnrollmentRequest(first.envelope.encoded)
    routing.fleet.clock.advance(by: 5)
    let (_, second, _) = try await routing.announcedRequest(EnrollmentScene.nodeGrant(id: "mac-11"))
    _ = try await routing.queue.submitEnrollmentRequest(second.envelope.encoded)

    let ask = try routing.scene.authority.pendingRequest(current: routing.fleet.roster)
    let pending = try await routing.queue.pendingEnrollmentRequests(ask)
    #expect(pending.map(\.envelope) == [first.envelope.encoded, second.envelope.encoded])
    #expect(pending.map(\.requestID) == [first.requestID, second.requestID])
    await expectRejection(.object(.replayed)) { try await routing.queue.pendingEnrollmentRequests(ask) }

    let approval = try await routing.approve(first, grant: EnrollmentScene.nodeGrant(id: "mac-10"))
    _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: first.requestID)
    let after = try await routing.queue.pendingEnrollmentRequests(
      try routing.scene.authority.pendingRequest(current: routing.fleet.roster))
    #expect(after.map(\.requestID) == [second.requestID])
    routing.fleet.clock.advance(by: 601)
    let expired = try await routing.queue.pendingEnrollmentRequests(
      try routing.scene.authority.pendingRequest(current: routing.fleet.roster))
    #expect(expired.isEmpty)
    #expect(try await routing.queue.pendingEnrollmentCount() == 0)
  }
}

/// The device fetches the response the authority stored, exact bytes, and adopts it once it catches up; until then
/// it waits. A request the coordinator does not hold is `not_found`.
@Test(.timeLimit(.minutes(1))) func theDeviceFetchesTheResponseTheAuthorityStored() async throws {
  for trust in [Fleet.Trust.production, .development] {
    let routing = try await Routing(trust: trust)
    let (_, pending, replyKey) = try await routing.announcedRequest()
    await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(pending.requestID) }
    _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
    #expect(try await routing.queue.enrollmentResponse(pending.requestID) == .waiting)

    let approval = try await routing.approve(pending)
    let stored = try await routing.queue.storeEnrollmentResponse(
      approval.response, requestID: pending.requestID)
    #expect(stored == EnrollmentResponseStorage(requestID: pending.requestID, stored: true))
    #expect(try await routing.queue.enrollmentResponse(pending.requestID) == .ready(approval.response))
    let again = try await routing.queue.storeEnrollmentResponse(
      approval.response, requestID: pending.requestID)
    #expect(again.stored == false)

    let opened = try pending.open(approval.response, replyKey: replyKey, clock: routing.fleet.clock)
    let adoption = try opened.adopt(
      chain: [routing.fleet.roster.encoded, approval.roster.encoded], clock: routing.fleet.clock)
    #expect(adoption.id == pending.claim.id)
  }
}

/// A response names a request the coordinator holds, the path's, and is stored once.
@Test(.timeLimit(.minutes(1))) func aResponseIsStoredOnceForARequestHeld() async throws {
  let routing = try await Routing()
  let (_, pending, _) = try await routing.announcedRequest()
  let approval = try await routing.approve(pending)
  await expectRejection(.notFound) {
    try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  }
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  await expectRejection(.pathBodyMismatch) {
    try await routing.queue.storeEnrollmentResponse(
      approval.response, requestID: SignedObjectHeader.newUniqueID())
  }
  _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  let object = try SignedObject(parsing: approval.response)
  let other = try SignedObject.sign(
    header: SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .enrollmentResponse,
      fleetID: Fleet.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: object.header.issuedAt,
      expiresAt: object.header.expiresAt, epoch: 1, rosterVersion: 1, signer: .developmentKey,
      audience: AuthorityPrekey.audience),
    body: object.body, signers: [.identity(.developmentKey, routing.fleet.developmentKey)]
  ).encoded
  await expectRejection(.conflictingResubmission) {
    try await routing.queue.storeEnrollmentResponse(other, requestID: pending.requestID)
  }
}

/// The sweep drops a slot once it expires, a request with no response once its slot's expiry and the clock
/// tolerance pass, and one with a response once the response's do.
@Test(.timeLimit(.minutes(1))) func theSweepDropsWhatHasExpired() async throws {
  let routing = try await Routing()
  let (_, answered, _) = try await routing.announcedRequest(EnrollmentScene.nodeGrant(id: "mac-10"))
  let (_, unanswered, _) = try await routing.announcedRequest(EnrollmentScene.nodeGrant(id: "mac-11"))
  _ = try await routing.queue.submitEnrollmentRequest(answered.envelope.encoded)
  _ = try await routing.queue.submitEnrollmentRequest(unanswered.envelope.encoded)
  let approval = try await routing.approve(answered, grant: EnrollmentScene.nodeGrant(id: "mac-10"))
  _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: answered.requestID)

  try await routing.harness.sweep(after: 601)
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_tokens") == 0)
  #expect(try await routing.queue.enrollmentResponse(unanswered.requestID) == .waiting)
  try await routing.harness.sweep(after: 120)
  await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(unanswered.requestID) }
  #expect(try await routing.queue.enrollmentResponse(answered.requestID) == .ready(approval.response))
  try await routing.harness.sweep(after: 3600)
  await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(answered.requestID) }
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_requests") == 0)
}

/// A response past its expiry and the clock tolerance is not served, whether or not the sweep has dropped it yet.
@Test(.timeLimit(.minutes(1))) func anExpiredResponseIsNotServedBeforeTheSweep() async throws {
  let routing = try await Routing()
  let (_, pending, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  let approval = try await routing.approve(pending)
  _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  let expiresAt = try SignedObject(parsing: approval.response).header.expiresAt
  let lastServed = SignedObjectHeader.lastFreshSecond(expiringAt: expiresAt)
  routing.fleet.clock.advance(by: TimeInterval(lastServed - routing.fleet.clock.unixSeconds))
  #expect(try await routing.queue.enrollmentResponse(pending.requestID) == .ready(approval.response))
  routing.fleet.clock.advance(by: 1)
  await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(pending.requestID) }
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_requests") == 1)
}

/// A request's envelope never changes, and its response is set once.
@Test(.timeLimit(.minutes(1))) func aHeldRequestChangesOnlyToTakeItsResponse() async throws {
  let routing = try await Routing()
  let (_, pending, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  try routing.harness.database.withConnection { connection in
    #expect(throws: (any Error).self) {
      try connection.run("UPDATE enrollment_requests SET envelope = x'00'")
    }
    #expect(throws: (any Error).self) { try connection.run("UPDATE enrollment_requests SET expires_at = 0") }
    try connection.run("UPDATE enrollment_requests SET response = x'01', response_expires_at = 1")
    #expect(throws: (any Error).self) {
      try connection.run("UPDATE enrollment_requests SET response = x'02'")
    }
  }
}

/// After a reset lowers the coordinator's mark (docs/spec/time.md, "Quarantine"), a copy of a response it took
/// before its clock ran ahead, its replay record pruned there, changes nothing: the response is held with its
/// request, and a request swept at the ahead time is not held at all.
@Test(.timeLimit(.minutes(1))) func aResponseTakenBeforeAResetChangesNothingAgain() async throws {
  let routing = try await Routing(trust: .production)
  let (_, pending, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(pending.envelope.encoded)
  let approval = try await routing.approve(pending)
  _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  routing.harness.clock.advance(by: 172_800)
  try await routing.queue.sweep()
  try routing.harness.database.withConnection { try $0.execute("DELETE FROM replay_entries") }
  routing.harness.clock.advance(by: -172_799)
  // The request was swept at the ahead time, past its slot.
  await expectRejection(.notFound) {
    try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  }
}

// What a caller with no key can make the coordinator do through enrollment (docs/spec/enrollment.md, "What a
// caller with no key costs"): anyone who reaches the listener may read the authority, send a request and read a
// response, and the coordinator opens none of what it is sent.

/// Everything a caller with no key asks of enrollment is answered from a read, except the one request a slot takes:
/// the authority, a response by request id, held or not, and every request refused or sent again.
@Test(.timeLimit(.minutes(1))) func whatACallerWithNoKeyAsksIsAnsweredFromARead() async throws {
  let routing = try await Routing()
  _ = try await routing.queue.publishEnrollmentPrekey(routing.scene.prekeyObject)
  let (_, pending, _) = try await routing.announcedRequest()
  let envelope = pending.envelope.encoded
  _ = try await routing.queue.submitEnrollmentRequest(envelope)
  let (orphan, _) = try routing.scene.device(routing.scene.issue().bundle)
  var altered = envelope
  altered[altered.count - 1] ^= 1
  // A transaction held open makes every write fail as the store being unavailable.
  try routing.harness.database.withConnection { try $0.execute("BEGIN") }
  #expect(try await routing.queue.enrollmentAuthority()?.prekey == routing.scene.prekeyObject)
  #expect(try await routing.queue.enrollmentResponse(pending.requestID) == .waiting)
  await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(UUID()) }
  await expectRejection(.tokenNotOpen) {
    try await routing.queue.submitEnrollmentRequest(orphan.envelope.encoded)
  }
  await expectRejection(.tokenUsed) {
    try await routing.queue.submitEnrollmentRequest(enrollmentEnvelope(envelope, request: UUID()))
  }
  await expectRejection(.conflictingResubmission) { try await routing.queue.submitEnrollmentRequest(altered) }
  await expectRejection(.enrollmentRequest(.invalidRequest)) {
    try await routing.queue.submitEnrollmentRequest(Data("x".utf8))
  }
  #expect(try await routing.queue.submitEnrollmentRequest(envelope).received == false)
  try routing.harness.database.withConnection { try $0.execute("ROLLBACK") }
}

/// However many requests anyone sends, under whatever ids, the coordinator holds at most one per slot the authority
/// opened, and raises one alert per window for those under no open slot.
@Test(.timeLimit(.minutes(1))) func aFloodOfRequestsHoldsAtMostOnePerSlot() async throws {
  let routing = try await Routing()
  let (_, first, _) = try await routing.announcedRequest()
  let (_, second, _) = try await routing.announcedRequest()
  let flood = 50
  for envelope in [first.envelope.encoded, second.envelope.encoded] {
    let taken = enrollmentEnvelope(envelope, request: UUID())
    #expect(try await routing.queue.submitEnrollmentRequest(taken).received)
    for _ in 1..<flood {
      await expectRejection(.tokenUsed) {
        try await routing.queue.submitEnrollmentRequest(enrollmentEnvelope(envelope, request: UUID()))
      }
    }
    for _ in 0..<flood {
      await expectRejection(.tokenNotOpen) {
        try await routing.queue.submitEnrollmentRequest(enrollmentEnvelope(envelope, naming: UUID()))
      }
    }
  }
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_requests") == 2)
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_tokens") == 2)
  #expect(try await routing.queue.pendingEnrollmentCount() == 2)
  #expect(routing.harness.alerts.everything.count == 1)
  #expect(
    routing.queue.metrics.series(MetricCatalog.enrollmentAttemptsTotal) == [
      ["result": "received"]: 2, ["result": "refused"]: Double(4 * flood - 2),
    ])
}

/// A request id still in the store but no longer held, before the sweep drops it, is refused as a conflicting
/// resubmission under another slot still open and not yet used, as a held one is, and leaves that slot for its own
/// device. Once that slot is used, the same envelope is `token_used`: the slot is checked first.
@Test(.timeLimit(.minutes(1))) func aRequestIDNoLongerHeldIsAConflictingResubmission() async throws {
  let routing = try await Routing()
  let (_, first, _) = try await routing.announcedRequest()
  _ = try await routing.queue.submitEnrollmentRequest(first.envelope.encoded)
  routing.fleet.clock.advance(by: 700)
  let (_, second, _) = try await routing.announcedRequest()
  routing.fleet.clock.advance(by: 21)
  await expectRejection(.notFound) { try await routing.queue.enrollmentResponse(first.requestID) }
  #expect(try routing.harness.scalar("SELECT count(*) FROM enrollment_requests") == 1)
  await expectRejection(.conflictingResubmission) {
    try await routing.queue.submitEnrollmentRequest(
      enrollmentEnvelope(second.envelope.encoded, request: first.requestID))
  }
  #expect(try await routing.queue.submitEnrollmentRequest(second.envelope.encoded).received)
  await expectRejection(.tokenUsed) {
    try await routing.queue.submitEnrollmentRequest(
      enrollmentEnvelope(second.envelope.encoded, request: first.requestID))
  }
}

/// A caller with no key cannot take, replace or answer another device's request, whatever it sends while the
/// request waits and after it is answered, and reading the response, as anyone holding the request id may, leaves
/// it for the device.
@Test(.timeLimit(.minutes(1))) func aCallerWithNoKeyCannotDisturbAnotherDevicesRequest() async throws {
  let routing = try await Routing()
  let (_, pending, replyKey) = try await routing.announcedRequest()
  let (_, elsewhere, _) = try await routing.announcedRequest()
  let envelope = pending.envelope.encoded
  var altered = envelope
  altered[altered.count - 1] ^= 1
  _ = try await routing.queue.submitEnrollmentRequest(envelope)

  func interfere() async throws {
    await expectRejection(.tokenUsed) {
      try await routing.queue.submitEnrollmentRequest(enrollmentEnvelope(envelope, request: UUID()))
    }
    // The device's request id, under the device's token and under another slot still open.
    for other in [altered, enrollmentEnvelope(elsewhere.envelope.encoded, request: pending.requestID)] {
      await expectRejection(.conflictingResubmission) {
        try await routing.queue.submitEnrollmentRequest(other)
      }
    }
    #expect(try await routing.queue.submitEnrollmentRequest(envelope).received == false)
    await #expect(throws: QueueRejection.self) {
      try await routing.queue.storeEnrollmentResponse(Data("x".utf8), requestID: pending.requestID)
    }
    for _ in 0..<20 { _ = try? await routing.queue.enrollmentResponse(pending.requestID) }
  }

  try await interfere()
  #expect(
    try routing.harness.scalar(
      "SELECT count(*) FROM enrollment_requests WHERE request_id = ?1 AND envelope = ?2 AND response IS NULL",
      [.blob(withUnsafeBytes(of: pending.requestID.uuid) { Data($0) }), .blob(envelope)]) == 1)
  let waiting = try await routing.queue.pendingEnrollmentRequests(
    try routing.scene.authority.pendingRequest(current: routing.fleet.roster))
  #expect(waiting.map(\.envelope) == [envelope])

  let approval = try await routing.approve(pending)
  _ = try await routing.queue.storeEnrollmentResponse(approval.response, requestID: pending.requestID)
  try await interfere()
  #expect(try await routing.queue.enrollmentResponse(pending.requestID) == .ready(approval.response))
  _ = try pending.open(approval.response, replyKey: replyKey, clock: routing.fleet.clock)
}

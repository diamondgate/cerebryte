import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// The authority's ledger: stored between operations, shared by copies of the authority, and swept.

extension AuthorityHarness {
  /// An authority over the same fleet and signer, given `ledger`: as the next process would start from storage.
  func reloaded(
    _ ledger: EnrollmentLedger, maximumResponseCount: Int = EnrollmentResponse.maximumCount,
    maximumRefusals: Int = EnrollmentAuthority.defaultMaximumRefusals
  ) throws(EnrollmentAuthorityError) -> EnrollmentAuthority {
    try EnrollmentAuthority(
      trust: fleet.fleetTrust, signer: Self.signer(fleet), clock: fleet.clock, ledger: ledger,
      maximumResponseCount: maximumResponseCount, maximumRefusals: maximumRefusals)
  }
}

/// A stored ledger holds token hashes and claims, never a token or a private key, and an authority that loads it,
/// with its prekey restored, refuses a token spent before, approves a request received before and receives a new one.
@Test(.timeLimit(.minutes(1))) func aStoredLedgerCarriesTheAuthorityOnWithoutSecrets() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let pending = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  _ = try harness.receive(pending)
  let stored = try JSONEncoder().encode(harness.authority.ledger)
  for bytes in [bundle.token.bytes, harness.prekey.seed, harness.prekey.representation] {
    #expect(stored.range(of: bytes) == nil)
    let base64 = bytes.base64EncodedString()
    // JSONEncoder writes `/` as `\/`, so base64 is searched for in both forms.
    for text in [
      base64, base64.replacingOccurrences(of: "/", with: "\\/"), Base64URL.encode(bytes), bytes.hex,
    ] {
      #expect(stored.range(of: Data(text.utf8)) == nil)
    }
  }
  // The ids of the prekeys published are kept, under `published_prekeys`; nothing else of a prekey is.
  let withoutPublished = String(decoding: stored, as: UTF8.self)
    .replacingOccurrences(of: #""published_prekeys""#, with: "")
  #expect(!withoutPublished.contains("prekey"))

  let ledger = try JSONDecoder().decode(EnrollmentLedger.self, from: stored)
  #expect(ledger == harness.authority.ledger)
  harness.authority = try harness.reloaded(ledger)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(harness.receiving(pending).refusal == .tokenUsed)
  let approval = try harness.approve(pending)
  #expect(approval.roster.document.identities.last?.id == AuthorityFixture.deviceID)
  #expect(harness.approving(pending).refusal == .requestNotPending)
  let fresh = try harness.device(
    harness.issue(AuthorityFixture.grant(id: "mac-10")), id: "mac-10", replyKey: PrekeyPrivateKey())
  #expect(try harness.receive(fresh).requestID == fresh.requestID)
}

/// Copies of an authority are one authority: a token spent through one is spent through the other.
@Test(.timeLimit(.minutes(1))) func copiesOfAnAuthorityShareOneLedger() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let first = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let second = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let copy = harness.authority
  _ = try copy.receive(first.envelope.encoded, chain: [harness.genesis])
  #expect(harness.receiving(second).refusal == .tokenUsed)
  #expect(harness.authority.ledger == copy.ledger)
}

/// Requests under one token arriving at once: one is received, and every other finds the token spent.
@Test(.timeLimit(.minutes(1))) func concurrentRequestsSpendATokenOnce() async throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let replyKey = try PrekeyPrivateKey()
  let envelopes = try (0..<6).map { _ in try harness.device(bundle, replyKey: replyKey).envelope.encoded }
  let authority = harness.authority
  let roster = harness.fleet.roster
  let results = await withTaskGroup(of: EnrollmentAuthorityError?.self) { group in
    for envelope in envelopes {
      group.addTask {
        do throws(EnrollmentAuthorityError) {
          _ = try authority.receive(envelope, chain: [roster])
          return nil
        } catch {
          return error
        }
      }
    }
    return await group.reduce(into: []) { $0.append($1) }
  }
  #expect(results.filter { $0 == nil }.count == 1)
  #expect(results.filter { $0 == EnrollmentAuthorityError.tokenUsed }.count == envelopes.count - 1)
}

/// Sweeping removes tokens past their lifetime and the requests under them, and keeps the rest.
@Test(.timeLimit(.minutes(1))) func sweepingRemovesWhatHasExpired() throws {
  var harness = try AuthorityHarness()
  let (spent, _, _) = try harness.pending()
  let unused = try harness.device(
    harness.issue(AuthorityFixture.grant(id: "mac-10")), replyKey: PrekeyPrivateKey())
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 300)
  let late = try harness.issue(AuthorityFixture.grant(id: "mac-11"))
  harness.fleet.clock.advance(by: 301)
  #expect(harness.authority.sweep() == 3)
  let ledger = harness.authority.ledger
  #expect(ledger.tokens.map(\.id) == [late.token.id] && ledger.requests.isEmpty)
  #expect(harness.receiving(unused).refusal == .noOpenToken)
  #expect(harness.approving(spent).refusal == .unknownRequest)
}

/// A sweep keeps a token through its last second, and removes it the second after.
@Test(.timeLimit(.minutes(1))) func sweepingKeepsATokenThroughItsLastSecond() throws {
  var harness = try AuthorityHarness()
  _ = try harness.issue()
  harness.fleet.clock.advance(by: TimeInterval(EnrollmentToken.lifetime))
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.authority.sweep() == 1)
}

/// A new process holds only what was stored: the ledger, and the prekey its owner kept apart. Given both, it opens a
/// request sealed before; given the ledger alone, it opens none, and spends nothing.
@Test(.timeLimit(.minutes(1))) func aReloadedAuthorityOpensRequestsWithItsRestoredPrekey() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let pending = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let ledger = harness.authority.ledger

  harness.authority = try harness.reloaded(ledger)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
  harness.authority = try harness.reloaded(ledger)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  let waiting = try harness.receive(pending)
  #expect(waiting.requestID == pending.requestID)
}

/// A restored prekey keeps its object's expiry: past it, it opens nothing.
@Test(.timeLimit(.minutes(1))) func aRestoredPrekeyExpiresWithItsObject() throws {
  var harness = try AuthorityHarness()
  let key = try PrekeyPrivateKey()
  let published = try harness.authority.publishPrekey(key, lifetime: 60, current: harness.genesis)
  let pending = try harness.device(harness.issue(), prekey: published, replyKey: PrekeyPrivateKey())
  harness.authority = try harness.reloaded(harness.authority.ledger)
  try harness.authority.restorePrekey(key, published: published)
  harness.fleet.clock.advance(by: 61)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
}

/// Only the authority's own `enrollment-prekey` for that key, still valid, is restored.
@Test(.timeLimit(.minutes(1))) func onlyTheAuthoritysOwnPrekeyIsRestored() throws {
  let harness = try AuthorityHarness()
  let development = try AuthorityHarness(trust: .development)
  func restoring(_ key: PrekeyPrivateKey, _ published: Data) -> EnrollmentAuthorityError? {
    do {
      try harness.authority.restorePrekey(key, published: published)
      return nil
    } catch {
      return error
    }
  }
  #expect(restoring(harness.prekey, development.prekeyObject) != nil)
  #expect(restoring(try PrekeyPrivateKey(), harness.prekeyObject) == .invalidPrekey(.invalidPublicKey))
  // Objects the authority's own key signed, but not as this authority: under another id, or another console.
  let vaultKey = harness.fleet.key(Fleet.vault)
  func signed(by signer: String, console: String) throws -> Data {
    let body = EnrollmentPrekeyBody(
      publicKey: harness.prekey.publicKeyRepresentation, console: console,
      consolePresenceKey: harness.fleet.consolePresenceKey.publicKey.rawRepresentation)
    return try harness.fleet.sign(
      .enrollmentPrekey, body: JSONEncoder().encode(body), by: signer, audience: AuthorityPrekey.audience,
      signingKey: vaultKey)
  }
  #expect(restoring(harness.prekey, try signed(by: Fleet.vault, console: Fleet.console)) == nil)
  #expect(
    restoring(harness.prekey, try signed(by: "vault-2", console: Fleet.console))
      == .invalidPrekey(.signersNotAuthorized))
  #expect(
    restoring(harness.prekey, try signed(by: Fleet.vault, console: "console-2"))
      == .invalidPrekey(.invalidConsole))
  #expect(restoring(harness.prekey, Data(harness.prekeyObject.dropLast())) != nil)
  harness.fleet.clock.advance(by: TimeInterval(AuthorityPrekey.maximumLifetime + 121))
  #expect(restoring(harness.prekey, harness.prekeyObject) == .invalidPrekey(.object(.expired)))
}

/// A prekey opens requests through its last second; past it, it opens nothing, and a sweep drops it.
@Test(.timeLimit(.minutes(1))) func anExpiredPrekeyOpensNothing() throws {
  var harness = try AuthorityHarness()
  let shortLived = try harness.publishing(lifetime: 60).get()
  let bundle = try harness.issue()
  let onTime = try harness.device(harness.issue(), prekey: shortLived, replyKey: PrekeyPrivateKey())
  let pending = try harness.device(bundle, prekey: shortLived, replyKey: PrekeyPrivateKey())
  harness.fleet.clock.advance(by: 60)
  #expect(try harness.receive(onTime).requestID == onTime.requestID)
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.authority.sweep() == 1)
  let held = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  #expect(try harness.receive(held).requestID == held.requestID)
}

/// A refused operation can change the ledger too: wrong words count, so the ledger stored after one carries the
/// count on, and the third wrong attempt across processes still refuses the request.
@Test(.timeLimit(.minutes(1))) func wrongAttemptsCarryOnThroughAStoredLedger() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let wrong = pending.fingerprint.groups[0].joined(separator: " ")
  for _ in 0..<2 {
    #expect(harness.approving(pending, typed: wrong).refusal == .fingerprintMismatch)
    harness.authority = try harness.reloaded(
      JSONDecoder().decode(EnrollmentLedger.self, from: JSONEncoder().encode(harness.authority.ledger)))
  }
  #expect(harness.approving(pending, typed: wrong).refusal == .fingerprintAttemptsExhausted)
}

/// The stored ledger names its format version, and a ledger of another version or none is not loaded. One of
/// version 1, stored before refusals and published prekeys were kept, is loaded as keeping none, and stored again as
/// version 2; one of version 1 that lists either, or of version 2 that lacks either, is not loaded.
@Test(.timeLimit(.minutes(1))) func aStoredLedgerNamesItsVersion() throws {
  var harness = try AuthorityHarness()
  _ = try harness.issue()
  _ = harness.receiving(Data("garbage".utf8))
  let stored = try JSONEncoder().encode(harness.authority.ledger)
  let object = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
  #expect(object["version"] as? Int == 2)
  #expect((object["refusals"] as? [Any])?.count == 1 && (object["published_prekeys"] as? [Any])?.count == 1)
  #expect(try JSONDecoder().decode(EnrollmentLedger.self, from: stored) == harness.authority.ledger)
  func refused(_ changed: [String: Any]) throws {
    let data = try JSONSerialization.data(withJSONObject: changed)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(EnrollmentLedger.self, from: data) }
  }
  for version: Any? in [1, 3, 0, "2", nil] {
    var changed = object
    changed["version"] = version
    try refused(changed)
  }
  for member in ["refusals", "published_prekeys"] {
    var lacking = object
    lacking[member] = nil
    try refused(lacking)
    lacking["version"] = 1
    try refused(lacking)
  }

  var earlierForm = object
  earlierForm["version"] = 1
  earlierForm["refusals"] = nil
  earlierForm["published_prekeys"] = nil
  let earlier = try JSONDecoder().decode(
    EnrollmentLedger.self, from: JSONSerialization.data(withJSONObject: earlierForm))
  let ledger = harness.authority.ledger
  #expect(earlier.tokens == ledger.tokens && earlier.requests == ledger.requests)
  #expect(earlier.refusals.isEmpty && earlier.publishedPrekeys.isEmpty)
  let storedAgain = try #require(
    try JSONSerialization.jsonObject(with: JSONEncoder().encode(earlier)) as? [String: Any])
  #expect(storedAgain["version"] as? Int == 2 && (storedAgain["refusals"] as? [Any])?.isEmpty == true)
  #expect((storedAgain["published_prekeys"] as? [Any])?.isEmpty == true)
}

/// A stored refusal names the SHA-256 of one envelope and the last second it is kept.
@Test(.timeLimit(.minutes(1))) func aStoredRefusalNamesAnEnvelope() throws {
  let hash = Data(repeating: 7, count: 32).base64EncodedString()
  func ledger(_ refusal: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "version": 2, "tokens": [Any](), "requests": [Any](), "refusals": [refusal],
      "published_prekeys": [Any](),
    ])
  }
  let stored = try JSONDecoder().decode(
    EnrollmentLedger.self, from: ledger(["envelope_hash": hash, "expires_at": 5]))
  #expect(stored.refusals == [.init(envelopeHash: Data(repeating: 7, count: 32), expiresAt: 5)])
  let invalid: [[String: Any]] = [
    ["expires_at": 5], ["envelope_hash": hash],
    ["envelope_hash": Data(count: 31).base64EncodedString(), "expires_at": 5],
    ["envelope_hash": Data(count: 33).base64EncodedString(), "expires_at": 5],
    ["request_id": UUID().uuidString, "expires_at": 5],
  ]
  for refusal in invalid {
    let data = try ledger(refusal)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(EnrollmentLedger.self, from: data) }
  }
}

// MARK: - Refusals

/// A refused envelope is kept by its SHA-256 until its token would have expired, and the clock tolerance after, and is
/// known as refused when it is offered again, however often it is refused again; an envelope never refused is not.
@Test(.timeLimit(.minutes(1))) func aRefusedEnvelopeIsKeptByItsHash() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let tokenExpiry = try #require(harness.authority.ledger.tokens.first?.expiresAt)
  let mistyped = try harness.device(bundle, id: "mac-10", replyKey: PrekeyPrivateKey())
  let envelope = mistyped.envelope.encoded
  #expect(!harness.authority.hasRefused(envelope))
  for _ in 0..<2 {
    #expect(harness.receiving(mistyped).refusal == .request(.box(.unsealFailed)))
  }
  #expect(
    harness.authority.ledger.refusals == [
      .init(
        envelopeHash: Data(SHA256.hash(data: envelope)),
        expiresAt: tokenExpiry + SignedObjectVerifier.clockTolerance)
    ])
  #expect(harness.authority.hasRefused(envelope))
  let corrected = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  #expect(!harness.authority.hasRefused(corrected.envelope.encoded))
}

/// Only the envelope refused is skipped: junk sent first under a request's id hides neither that request nor its
/// token, and the request is opened.
@Test(.timeLimit(.minutes(1))) func junkUnderARequestIDDoesNotHideTheRequest() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let junk = EnrollmentEnvelope(
    tokenID: pending.envelope.tokenID, requestID: pending.requestID, box: Data("junk".utf8)
  ).encoded
  #expect(harness.receiving(junk).refusal != nil)
  #expect(harness.authority.hasRefused(junk) && !harness.authority.hasRefused(pending.envelope.encoded))
  harness.authority = try harness.reloaded(harness.authority.ledger)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(!harness.authority.hasRefused(pending.envelope.encoded))
  #expect(try harness.receive(pending).requestID == pending.requestID)
}

/// A refusal for the authority's own state says nothing about the request, and is not kept: one refused for a
/// prekey not restored is opened by a later authority given the prekey, and one refused for a chain not whole is
/// opened once the chain is.
@Test(.timeLimit(.minutes(1))) func aRefusalForTheAuthoritysStateIsNotKept() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let envelope = pending.envelope.encoded
  harness.authority = try harness.reloaded(harness.authority.ledger)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.receiving(envelope, chain: []).refusal == .chainNotHeld)
  #expect(harness.authority.ledger.refusals.isEmpty && !harness.authority.hasRefused(envelope))

  harness.authority = try harness.reloaded(harness.authority.ledger)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(try harness.receive(pending).requestID == pending.requestID)
}

/// An authority that holds no prekey at all opens no request, so a refusal for a prekey not held is its own, whatever
/// id the box names and whether or not the ledger notes it published: none is kept, and once the prekey is restored
/// the request is opened.
@Test(.timeLimit(.minutes(1))) func aRefusalWhileHoldingNoPrekeyIsNotKept() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let prekeyID = try SignedObject(parsing: harness.prekeyObject).header.uniqueID.bytes
  var patched = pending.envelope.encoded
  let at = try #require(patched.firstRange(of: prekeyID)).lowerBound
  patched[at] ^= 1
  var unnoted = harness.authority.ledger
  unnoted.publishedPrekeys = []
  harness.authority = try harness.reloaded(unnoted)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.receiving(patched).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.authority.ledger.refusals.isEmpty)

  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(try harness.receive(pending).requestID == pending.requestID)
}

/// An envelope that does not parse, and one under a token the ledger does not hold, are kept for the longest
/// lifetime a token has.
@Test(.timeLimit(.minutes(1))) func aRefusalWithNoTokenIsKeptForATokensLifetime() throws {
  var harness = try AuthorityHarness()
  let unknown = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  harness.authority = try harness.reloaded(EnrollmentLedger())
  let garbage = Data("garbage".utf8)
  #expect(harness.receiving(garbage).refusal == .request(.invalidRequest))
  #expect(harness.receiving(unknown).refusal == .noOpenToken)
  let keptUntil = harness.fleet.clock.unixSeconds + EnrollmentToken.lifetime
  #expect(
    harness.authority.ledger.refusals == [
      .init(envelopeHash: Data(SHA256.hash(data: garbage)), expiresAt: keptUntil),
      .init(envelopeHash: Data(SHA256.hash(data: unknown.envelope.encoded)), expiresAt: keptUntil),
    ])
  #expect(harness.authority.hasRefused(garbage) && harness.authority.hasRefused(unknown.envelope.encoded))
  #expect(!harness.authority.hasRefused(Data("garbagf".utf8)))
}

/// A refusal under a token is kept until the token's expiry and the clock tolerance after, however late in the token's
/// life it was made, as the router's slot may close that much later by this clock; one under no token for a token's
/// lifetime from the refusal. A sweep keeps each through its last second and drops it the second after.
@Test(.timeLimit(.minutes(1))) func aSweepDropsARefusalOnceItExpires() throws {
  var harness = try AuthorityHarness()
  let mistyped = try harness.device(harness.issue(), id: "mac-10", replyKey: PrekeyPrivateKey())
  let tokenExpiry = try #require(harness.authority.ledger.tokens.first?.expiresAt)
  harness.fleet.clock.advance(by: 300)
  _ = harness.receiving(mistyped)
  let garbage = Data("garbage".utf8)
  _ = harness.receiving(garbage)
  let keptUntil = tokenExpiry + SignedObjectVerifier.clockTolerance
  let garbageKeptUntil = harness.fleet.clock.unixSeconds + EnrollmentToken.lifetime
  #expect(harness.authority.ledger.refusals.map(\.expiresAt) == [keptUntil, garbageKeptUntil])

  harness.fleet.clock.advance(by: TimeInterval(tokenExpiry + 1 - harness.fleet.clock.unixSeconds))
  #expect(harness.authority.sweep() == 1)
  #expect(harness.authority.ledger.tokens.isEmpty && harness.authority.hasRefused(mistyped.envelope.encoded))
  harness.fleet.clock.advance(by: TimeInterval(keptUntil - harness.fleet.clock.unixSeconds))
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.authority.sweep() == 1)
  #expect(!harness.authority.hasRefused(mistyped.envelope.encoded) && harness.authority.hasRefused(garbage))
  harness.fleet.clock.advance(by: TimeInterval(garbageKeptUntil - harness.fleet.clock.unixSeconds))
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.authority.sweep() == 1)
  #expect(harness.authority.ledger.refusals.isEmpty)
}

/// A box naming a prekey id this authority never published is the request's refusal, though it reads as a prekey not
/// held: anyone can write any id there. It is kept, and a later run given every prekey skips it.
@Test(.timeLimit(.minutes(1))) func aBoxNamingAnUnpublishedPrekeyIsKept() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let prekeyID = try SignedObject(parsing: harness.prekeyObject).header.uniqueID.bytes
  var patched = pending.envelope.encoded
  let at = try #require(patched.firstRange(of: prekeyID)).lowerBound
  patched[at] ^= 1
  #expect(harness.receiving(patched).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.authority.ledger.refusals.count == 1 && harness.authority.hasRefused(patched))

  harness.authority = try harness.reloaded(harness.authority.ledger)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(harness.authority.hasRefused(patched) && !harness.authority.hasRefused(pending.envelope.encoded))
  #expect(try harness.receive(pending).requestID == pending.requestID)
}

/// A box naming a prekey this authority published but that has expired asks for a key no authority holds any more:
/// the refusal is kept.
@Test(.timeLimit(.minutes(1))) func aBoxNamingAnExpiredPrekeyIsKept() throws {
  var harness = try AuthorityHarness()
  let shortLived = try harness.publishing(lifetime: 60).get()
  let pending = try harness.device(harness.issue(), prekey: shortLived, replyKey: PrekeyPrivateKey())
  harness.fleet.clock.advance(by: 61)
  #expect(harness.receiving(pending).refusal == .request(.box(.prekeyNotHeld)))
  #expect(harness.authority.hasRefused(pending.envelope.encoded))
}

/// The ledger notes each prekey the authority publishes or restores, once, until its expiry.
@Test(.timeLimit(.minutes(1))) func theLedgerNotesEachPrekeyPublished() throws {
  var harness = try AuthorityHarness()
  let header = try SignedObject(parsing: harness.prekeyObject).header
  let noted = EnrollmentLedger.PublishedPrekey(id: header.uniqueID, expiresAt: header.expiresAt)
  #expect(harness.authority.ledger.publishedPrekeys == [noted])
  harness.authority = try harness.reloaded(EnrollmentLedger())
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  try harness.authority.restorePrekey(harness.prekey, published: harness.prekeyObject)
  #expect(harness.authority.ledger.publishedPrekeys == [noted])
  harness.fleet.clock.advance(by: TimeInterval(header.expiresAt - harness.fleet.clock.unixSeconds + 1))
  _ = harness.authority.sweep()
  #expect(harness.authority.ledger.publishedPrekeys.isEmpty)
}

/// The ledger keeps at most the authority's maximum of refusals. Past it the oldest are dropped, and counted; a
/// ledger stored under a higher maximum is cut to the lower one at its next refusal.
@Test(.timeLimit(.minutes(1))) func refusalsPastTheMaximumDropTheOldest() throws {
  var harness = try AuthorityHarness()
  let maximum = EnrollmentAuthority.maximumRefusalsRange.lowerBound
  let higher = maximum + 4
  harness.authority = try harness.reloaded(EnrollmentLedger(), maximumRefusals: higher)
  let envelopes = (0...higher + 1).map { Data("garbage \($0)".utf8) }
  for envelope in envelopes.dropLast() { _ = harness.receiving(envelope) }
  #expect(harness.authority.ledger.refusals.count == higher)
  #expect(harness.authority.refusalsDropped == 1)
  #expect(!harness.authority.hasRefused(envelopes[0]))
  #expect(envelopes.dropFirst().dropLast().allSatisfy(harness.authority.hasRefused))

  harness.authority = try harness.reloaded(harness.authority.ledger, maximumRefusals: maximum)
  #expect(harness.authority.refusalsDropped == 0)
  _ = harness.receiving(envelopes[higher + 1])
  #expect(harness.authority.ledger.refusals.count == maximum)
  #expect(harness.authority.refusalsDropped == higher + 1 - maximum)
  #expect(envelopes.suffix(maximum).allSatisfy(harness.authority.hasRefused))
  #expect(!envelopes.dropLast(maximum).contains(where: harness.authority.hasRefused))
}

/// An authority keeps from 16 to 16,384 refusals, 1,024 unless told otherwise.
@Test(.timeLimit(.minutes(1))) func theMaximumOfRefusalsIsBounded() throws {
  let harness = try AuthorityHarness()
  let range = EnrollmentAuthority.maximumRefusalsRange
  #expect(range == 16...16_384 && EnrollmentAuthority.defaultMaximumRefusals == 1_024)
  for maximum in [range.lowerBound - 1, range.upperBound + 1, 0, -1] {
    #expect(throws: EnrollmentAuthorityError.invalidMaximumRefusals) {
      try harness.reloaded(EnrollmentLedger(), maximumRefusals: maximum)
    }
  }
  for maximum in [range.lowerBound, range.upperBound] {
    _ = try harness.reloaded(EnrollmentLedger(), maximumRefusals: maximum)
  }
  #expect(throws: EnrollmentAuthorityError.invalidMaximumRefusals) {
    try EnrollmentAuthority(
      trust: harness.fleet.fleetTrust, signer: AuthorityHarness.signer(harness.fleet),
      clock: harness.fleet.clock,
      maximumRefusals: range.upperBound + 1)
  }
}

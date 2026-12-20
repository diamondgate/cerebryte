import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// The authority's ledger: stored between operations, shared by copies of the authority, and swept.

extension AuthorityHarness {
  /// An authority over the same fleet and signer, given `ledger`: as the next process would start from storage.
  func reloaded(
    _ ledger: EnrollmentLedger, maximumResponseCount: Int = EnrollmentResponse.maximumCount
  ) throws -> EnrollmentAuthority {
    try EnrollmentAuthority(
      trust: fleet.fleetTrust, signer: Self.signer(fleet), clock: fleet.clock, ledger: ledger,
      maximumResponseCount: maximumResponseCount)
  }
}

/// A stored ledger holds token hashes and claims, never a token or a private key, and an authority that loads it,
/// with its prekey restored, refuses a token spent before, approves a request received before and receives a new one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredLedgerCarriesTheAuthorityOnWithoutSecrets() throws {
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
  #expect(stored.range(of: Data("prekey".utf8)) == nil)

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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func copiesOfAnAuthorityShareOneLedger() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func concurrentRequestsSpendATokenOnce() async throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func sweepingRemovesWhatHasExpired() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func sweepingKeepsATokenThroughItsLastSecond() throws {
  var harness = try AuthorityHarness()
  _ = try harness.issue()
  harness.fleet.clock.advance(by: TimeInterval(EnrollmentToken.lifetime))
  #expect(harness.authority.sweep() == 0)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.authority.sweep() == 1)
}

/// A new process holds only what was stored: the ledger, and the prekey its owner kept apart. Given both, it opens a
/// request sealed before; given the ledger alone, it opens none, and spends nothing.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReloadedAuthorityOpensRequestsWithItsRestoredPrekey() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRestoredPrekeyExpiresWithItsObject() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyTheAuthoritysOwnPrekeyIsRestored() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anExpiredPrekeyOpensNothing() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func wrongAttemptsCarryOnThroughAStoredLedger() throws {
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

/// The stored ledger names its format version, and a ledger of another version or none is not loaded.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aStoredLedgerNamesItsVersion() throws {
  var harness = try AuthorityHarness()
  _ = try harness.issue()
  let stored = try JSONEncoder().encode(harness.authority.ledger)
  let object = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
  #expect(object["version"] as? Int == 1)
  #expect(try JSONDecoder().decode(EnrollmentLedger.self, from: stored) == harness.authority.ledger)
  for version: Any? in [2, 0, "1", nil] {
    var changed = object
    changed["version"] = version
    let data = try JSONSerialization.data(withJSONObject: changed)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(EnrollmentLedger.self, from: data) }
  }
}

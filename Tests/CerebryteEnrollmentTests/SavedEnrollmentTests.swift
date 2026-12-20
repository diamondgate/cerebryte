import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// A pending enrollment saved by the device and restored after a restart: the same request, answered the same way.

/// `saved` with the members of `other`'s saved form named in `members` put in place of its own.
private func mixing(_ saved: Data, _ other: Data, members: [String]) throws -> Data {
  var mine = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
  let theirs = try #require(try JSONSerialization.jsonObject(with: other) as? [String: Any])
  for member in members { mine[member] = theirs[member] }
  return try JSONSerialization.data(withJSONObject: mine, options: [.sortedKeys])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRestoredEnrollmentIsTheRequestSavedAndAdoptsItsAnswer() throws {
  for trust in [Fleet.Trust.production, .development] {
    let fixture = try AdoptionFixture(trust: trust)
    let restored = try PendingEnrollment(restoring: try fixture.pending.saved())
    #expect(restored.claim == fixture.pending.claim)
    #expect(restored.envelope.encoded == fixture.pending.envelope.encoded)
    #expect(restored.authority.encoded == fixture.pending.authority.encoded)
    #expect(restored.fingerprint == fixture.pending.fingerprint)
    let opened = try restored.open(
      try fixture.response(), replyKey: fixture.replyKey, clock: fixture.fleet.clock)
    let adoption = try opened.adopt(chain: fixture.defaultChain, clock: fixture.fleet.clock)
    #expect(adoption.id == AuthorityFixture.deviceID)
  }
}

/// The prekey's time is not checked again: the request was sealed to it while it was valid.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anEnrollmentIsRestoredAfterItsAuthorityPrekeyExpired() throws {
  let fixture = try AdoptionFixture()
  fixture.fleet.clock.advance(
    by: TimeInterval(AuthorityPrekey.maximumLifetime + SignedObjectVerifier.clockTolerance + 1))
  #expect(throws: AuthorityRejection.self) {
    try AuthorityPrekey.verify(
      fixture.pending.authority.encoded, key: fixture.pending.authority.identityKey, fleetID: Fleet.fleetID,
      clock: fixture.fleet.clock)
  }
  #expect(try PendingEnrollment(restoring: try fixture.pending.saved()).claim == fixture.pending.claim)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSavedEnrollmentWhosePartsDoNotBelongTogetherIsRefused() throws {
  let fixture = try AdoptionFixture()
  // The development key is another authority, with another key.
  let saved = try fixture.pending.saved()
  let others = try AdoptionFixture(trust: .development).pending.saved()
  let cases: [(String, Data)] = [
    // Another authority's key and prekey: not the key the claim names by its hash.
    ("authority", try mixing(saved, others, members: ["authority_key", "prekey"])),
    // Another key's prekey under the claim's authority key.
    ("prekey", try mixing(saved, others, members: ["prekey"])),
    // Another request's envelope.
    ("envelope", try mixing(saved, others, members: ["envelope"])),
    ("member", try mixing(saved, Data(#"{"token":"x"}"#.utf8), members: ["token"])),
    ("garbage", Data("{".utf8)),
  ]
  for (name, mixed) in cases {
    #expect(throws: SavedEnrollmentError(), "\(name)") { try PendingEnrollment(restoring: mixed) }
  }
}

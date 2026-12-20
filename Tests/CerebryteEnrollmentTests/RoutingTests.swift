import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// The authority's messages to the coordinator that routes enrollment: the token announcement, which opens one
// request slot, and the request for the requests waiting.

/// The object `encoded` is, after checking it was signed by the harness's authority alone.
private func authoritySigned(_ encoded: Data, by harness: AuthorityHarness) throws -> SignedObject {
  let object = try SignedObject(parsing: encoded)
  #expect(object.header.signer == AuthorityHarness.signer(harness.fleet).reference)
  #expect(object.header.presenceSigner == nil)
  #expect(object.signatures.count == 1)
  try harness.authorityKey.verify(
    try #require(object.signatures.first).signature, for: object.signatureInput,
    context: object.header.objectType.signatureContext(major: object.header.protocolVersion.major))
  return object
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTokenIsAnnouncedByItsIDUntilItExpires() throws {
  for trust in [Fleet.Trust.production, .development] {
    var harness = try AuthorityHarness(trust: trust)
    let bundle = try harness.issue()
    harness.fleet.clock.advance(by: 100)
    let announcement = try harness.authority.announce(bundle.token.id, current: harness.genesis)
    let object = try authoritySigned(announcement, by: harness)
    let header = object.header
    #expect(header.objectType == .enrollmentToken)
    #expect(header.audience == EnrollmentRouting.audience)
    #expect(header.fleetID == Fleet.fleetID)
    #expect(header.issuedAt == harness.fleet.clock.unixSeconds)
    #expect(header.expiresAt == Fleet.start + EnrollmentToken.lifetime)
    #expect(header.rosterVersion == harness.genesis.rosterVersion)
    #expect(header.epoch == harness.genesis.document.epoch)
    let body = try StrictJSONBody.decode(EnrollmentTokenBody.self, from: object.body)
    #expect(body.tokenID == bundle.token.id)
    #expect(!String(decoding: object.body, as: UTF8.self).contains(bundle.line))
  }
}

/// Only an open token of this authority is announced: never one it did not issue, one a request spent, or one whose
/// lifetime has passed, which could open no slot a request could still use.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyAnOpenTokenIsAnnounced() throws {
  var harness = try AuthorityHarness()
  func announcing(_ id: UUID) -> EnrollmentAuthorityError? {
    do {
      _ = try harness.authority.announce(id, current: harness.genesis)
      return nil
    } catch {
      return error
    }
  }
  #expect(announcing(EnrollmentToken().id) == .noOpenToken)
  let spent = try harness.issue()
  _ = try harness.receive(try harness.device(spent, replyKey: PrekeyPrivateKey()))
  #expect(announcing(spent.token.id) == .tokenUsed)
  let open = try harness.issue()
  harness.fleet.clock.advance(by: TimeInterval(EnrollmentToken.lifetime - 1))
  #expect(announcing(open.token.id) == nil)
  harness.fleet.clock.advance(by: 1)
  #expect(announcing(open.token.id) == .tokenExpired)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theWaitingRequestsAreAskedForBriefly() throws {
  for trust in [Fleet.Trust.production, .development] {
    let harness = try AuthorityHarness(trust: trust)
    let first = try authoritySigned(
      try harness.authority.pendingRequest(current: harness.genesis), by: harness)
    let second = try authoritySigned(
      try harness.authority.pendingRequest(current: harness.genesis), by: harness)
    #expect(first.header.objectType == .enrollmentPending)
    #expect(first.header.audience == EnrollmentRouting.audience)
    #expect(first.header.expiresAt - first.header.issuedAt == EnrollmentRouting.pendingLifetime)
    #expect(EnrollmentRouting.pendingLifetime == 120)
    #expect(first.body == Data("{}".utf8))
    #expect(first.header.uniqueID != second.header.uniqueID)
  }
}

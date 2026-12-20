import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aProductionAuthorityIsCheckedAgainstTheBundle() throws {
  let fixture = try AuthorityFixture()
  let encoded = try fixture.prekeyObject()
  let authority = try AuthorityPrekey.check(
    encoded, authorityKey: fixture.key.publicKey.rawRepresentation, bundle: fixture.bundle(),
    clock: fixture.fleet.clock)
  #expect(authority.signer == .rosterKey(Fleet.vault) && !authority.isDevelopment)
  #expect(authority.fleetID == Fleet.fleetID)
  #expect(authority.identityKey.rawRepresentation == fixture.key.publicKey.rawRepresentation)
  #expect(authority.console == Fleet.console)
  #expect(
    authority.consolePresenceKey?.rawRepresentation
      == fixture.fleet.consolePresenceKey.publicKey.rawRepresentation)
  #expect(authority.prekeyID == (try SignedObject(parsing: encoded).header.uniqueID))
  #expect(authority.encoded == encoded && authority.expiresAt == fixture.now + 86_400)
  #expect(authority.recipient.id == Fleet.vault && authority.recipient.prekeyID == authority.prekeyID)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDevelopmentAuthorityHasNoConsole() throws {
  let fixture = try AuthorityFixture(trust: .development)
  let authority = try fixture.verifiedAuthority()
  #expect(authority.signer == .developmentKey && authority.isDevelopment)
  #expect(authority.console == nil && authority.consolePresenceKey == nil)
  #expect(authority.recipient.id == "development-key")
}

/// Step 4: the served key must hash to the bundle's, and the prekey must be signed by it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anotherKeyIsAnAuthorityKeyMismatch() throws {
  let fixture = try AuthorityFixture()
  let other = try AuthorityFixture.otherKey.get()
  let cases: [(object: Data, served: Data)] = [
    // A key that is not the bundle's, signing its own prekey.
    (try fixture.prekeyObject(signingKey: other), other.publicKey.rawRepresentation),
    // The bundle's key served, but another key signed the prekey.
    (try fixture.prekeyObject(signingKey: other), fixture.key.publicKey.rawRepresentation),
    // Bytes that are not a key at all.
    (try fixture.prekeyObject(), Data(fixture.key.publicKey.rawRepresentation.dropLast())),
  ]
  for (object, served) in cases {
    #expect(throws: AuthorityRejection.authorityKeyMismatch) {
      try AuthorityPrekey.check(
        object, authorityKey: served, bundle: fixture.bundle(), clock: fixture.fleet.clock)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theAuthorityPrekeyIsAnEnrollmentPrekeyForThisFleet() throws {
  let fixture = try AuthorityFixture()
  let now = fixture.now
  let cases: [(Data, SignedObjectRejection)] = [
    (try fixture.prekeyObject(audience: "fleet"), .wrongAudience),
    (try fixture.prekeyObject(fleetID: Fleet.otherFleetID), .wrongFleet),
    (try fixture.prekeyObject(type: .prekey), .unexpectedObjectType),
    (try fixture.prekeyObject(lifetime: 172_801), .lifetimeTooLong),
    (try fixture.prekeyObject(issuedAt: now + 121), .notYetValid),
    (try fixture.prekeyObject(issuedAt: now - 3721, lifetime: 3600), .expired),
    (Data([0x00]), .malformed),
  ]
  for (encoded, reason) in cases {
    #expect(throws: AuthorityRejection.object(reason)) {
      try AuthorityPrekey.check(
        encoded, authorityKey: fixture.key.publicKey.rawRepresentation, bundle: fixture.bundle(),
        clock: fixture.fleet.clock)
    }
  }
  for encoded in [
    try fixture.prekeyObject(lifetime: 172_800), try fixture.prekeyObject(issuedAt: now + 120),
    try fixture.prekeyObject(issuedAt: now - 3720, lifetime: 3600),
  ] {
    _ = try AuthorityPrekey.check(
      encoded, authorityKey: fixture.key.publicKey.rawRepresentation, bundle: fixture.bundle(),
      clock: fixture.fleet.clock)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theAuthorityPrekeyCarriesOneIdentitySignature() throws {
  let fixture = try AuthorityFixture()
  let cases = [
    try fixture.prekeyObject(presence: fixture.fleet.consolePresenceKey),
    try fixture.prekeyObject(signer: .sessionCertificate(Data(count: 32))),
  ]
  for encoded in cases {
    #expect(throws: AuthorityRejection.signersNotAuthorized) {
      try AuthorityPrekey.check(
        encoded, authorityKey: fixture.key.publicKey.rawRepresentation, bundle: fixture.bundle(),
        clock: fixture.fleet.clock)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theConsoleFieldsMustFitTheSigner() throws {
  let production = try AuthorityFixture()
  let development = try AuthorityFixture(trust: .development)
  let xwing = production.prekey.publicKeyRepresentation
  let console = production.fleet.consolePresenceKey.publicKey.rawRepresentation
  let cases: [(AuthorityFixture, EnrollmentPrekeyBody)] = [
    (production, EnrollmentPrekeyBody(publicKey: xwing, console: nil, consolePresenceKey: nil)),
    (production, EnrollmentPrekeyBody(publicKey: xwing, console: Fleet.console, consolePresenceKey: nil)),
    (production, EnrollmentPrekeyBody(publicKey: xwing, console: nil, consolePresenceKey: console)),
    (production, EnrollmentPrekeyBody(publicKey: xwing, console: "bad id", consolePresenceKey: console)),
    (
      production,
      EnrollmentPrekeyBody(publicKey: xwing, console: Fleet.console, consolePresenceKey: console.dropLast())
    ),
    (
      production,
      EnrollmentPrekeyBody(
        publicKey: xwing, console: Fleet.console,
        consolePresenceKey: production.key.publicKey.rawRepresentation)
    ),
    (
      development, EnrollmentPrekeyBody(publicKey: xwing, console: Fleet.console, consolePresenceKey: console)
    ),
  ]
  for (fixture, body) in cases {
    #expect(throws: AuthorityRejection.invalidConsole) {
      try AuthorityPrekey.check(
        fixture.prekeyObject(body: JSONEncoder().encode(body)),
        authorityKey: fixture.key.publicKey.rawRepresentation,
        bundle: fixture.bundle(), clock: fixture.fleet.clock)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theAuthorityPrekeyBodyIsStrict() throws {
  let fixture = try AuthorityFixture(trust: .development)
  let key = fixture.prekey.publicKeyRepresentation
  var unreduced = key
  unreduced[0] = 0xFF
  unreduced[1] = 0xFF
  let bodies: [(String, AuthorityRejection)] = [
    (#"{"public_key":"\#(key.base64EncodedString())","next":1}"#, .body(.unknownField)),
    (#"{"public_key":"\#(key.base64EncodedString())","console":null}"#, .body(.unknownField)),
    (#"{}"#, .body(.malformedBody)),
    (#"{"public_key":"\#(key.dropLast().base64EncodedString())"}"#, .invalidPublicKey),
    (#"{"public_key":"\#(unreduced.base64EncodedString())"}"#, .invalidPublicKey),
  ]
  for (body, reason) in bodies {
    #expect(throws: reason) {
      try AuthorityPrekey.check(
        fixture.prekeyObject(body: Data(body.utf8)), authorityKey: fixture.key.publicKey.rawRepresentation,
        bundle: fixture.bundle(), clock: fixture.fleet.clock)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func authorityReasonsAreStable() {
  #expect(AuthorityRejection.authorityKeyMismatch.reason == "authority_key_mismatch")
  #expect(AuthorityRejection.object(.expired).reason == "expired")
  #expect(AuthorityRejection.signersNotAuthorized.reason == "signers_not_authorized")
  #expect(AuthorityRejection.body(.unknownField).reason == "unknown_field")
  #expect(AuthorityRejection.invalidPublicKey.reason == "invalid_public_key")
  #expect(AuthorityRejection.invalidConsole.reason == "invalid_console")
}

import CerebryteProtocol
import Foundation
import Testing

/// A production fleet at roster version 1 and the reset verifier of a node in it.
private struct Resets {
  let fleet: RosterFixture
  let current: VerifiedRoster

  init() throws {
    fleet = try RosterFixture()
    current = try fleet.productionGenesis()
  }

  var verifier: ClockResetVerifier {
    ClockResetVerifier(
      fleetID: Fixture.fleet, trust: .production(genesisAnchor: fleet.anchor()), clock: fleet.clock)
  }

  var authority: [ObjectSigner] {
    [
      .identity(.rosterKey("vault-1"), fleet.vaultNode),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ]
  }

  func signed(
    node: String = "worker-1", replaces: Int64 = Fixture.now + 3600, reason: String = "clock corrected",
    signers: [ObjectSigner]? = nil, issuedAt: Int64 = Fixture.now, lifetime: Int64 = 300,
    rosterVersion: UInt64 = 1, epoch: UInt64 = 1, fleetID: UUID = Fixture.fleet, body: Data? = nil,
    audience: String = RosterVerifier.audience, type: ObjectType = .clockReset
  ) throws -> Data {
    let signers = signers ?? authority
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch, rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    let body =
      try body
      ?? JSONEncoder().encode(ClockResetBody(nodeID: node, replacesHighWater: replaces, reason: reason))
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  func verify(_ encoded: Data) throws(ClockResetRejection) -> VerifiedClockReset {
    try verifier.verify(encoded, current: current, highestEpochSeen: current.document.epoch)
  }
}

@Test(.timeLimit(.minutes(1))) func aResetSignedAsARosterIsVerifiedWithItsBody() throws {
  let resets = try Resets()
  let encoded = try resets.signed(reason: "NTP server misconfigured; corrected at 10:02")
  let reset = try resets.verify(encoded)
  #expect(
    reset.body
      == ClockResetBody(
        nodeID: "worker-1", replacesHighWater: Fixture.now + 3600,
        reason: "NTP server misconfigured; corrected at 10:02"))
  #expect(reset.object.encoded == encoded)
  #expect(!reset.acceptedUnderDevelopmentKey)
  // It is recorded nowhere: the same bytes verify again. A node applies it once because it names the mark.
  _ = try resets.verify(encoded)
}

@Test(.timeLimit(.minutes(1))) func aResetNeedsAVaultNodesIdentityAndAConsolesPresence() throws {
  let resets = try Resets()
  let fleet = resets.fleet
  let refused: [[ObjectSigner]] = [
    [.identity(.rosterKey("vault-1"), fleet.vaultNode)],
    [
      .identity(.rosterKey("worker-1"), fleet.worker),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ],
    [
      .identity(.rosterKey("console-1"), fleet.console),
      .presence(.rosterKey("console-1"), fleet.consolePresence),
    ],
    [
      .identity(.rosterKey("vault-1"), fleet.vaultNode),
      .presence(.rosterKey("laptop"), fleet.operatorPresence),
    ],
  ]
  for signers in refused {
    #expect(throws: ClockResetRejection.signersNotAuthorized) {
      try resets.verify(try resets.signed(signers: signers))
    }
  }
  #expect(throws: ClockResetRejection.object(.developmentSignerNotAccepted)) {
    try resets.verify(try resets.signed(signers: [.identity(.developmentKey, fleet.developmentKey)]))
  }
  #expect(throws: ClockResetRejection.object(.invalidSignature)) {
    try resets.verify(
      try resets.signed(signers: [
        .identity(.rosterKey("vault-1"), fleet.worker),
        .presence(.rosterKey("console-1"), fleet.consolePresence),
      ]))
  }
}

@Test(.timeLimit(.minutes(1))) func underDevelopmentTrustAResetIsSignedByTheDevelopmentKeyAlone() throws {
  let fleet = try RosterFixture()
  let current = try fleet.developmentGenesis()
  let verifier = ClockResetVerifier(
    fleetID: Fixture.fleet, trust: .insecureDevelopment(developmentKey: fleet.developmentKey.publicKey),
    clock: fleet.clock)
  let resets = try Resets()
  let verified = try verifier.verify(
    try resets.signed(signers: [.identity(.developmentKey, fleet.developmentKey)]), current: current,
    highestEpochSeen: 1)
  #expect(verified.acceptedUnderDevelopmentKey)
  #expect(throws: ClockResetRejection.signersNotAuthorized) {
    try verifier.verify(try resets.signed(), current: current, highestEpochSeen: 1)
  }
  // A production roster under development trust, and the reverse, are refused before anything else.
  #expect(throws: ClockResetRejection.trustModeMismatch) {
    try verifier.verify(try resets.signed(), current: resets.current, highestEpochSeen: 1)
  }
  #expect(throws: ClockResetRejection.trustModeMismatch) {
    try resets.verifier.verify(try resets.signed(), current: current, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func aResetGetsTheChecksEverySignedObjectGets() throws {
  let resets = try Resets()
  let refused: [(Data, SignedObjectRejection)] = [
    (try resets.signed(lifetime: 301), .lifetimeTooLong),
    (try resets.signed(audience: "worker-1"), .wrongAudience),
    (try resets.signed(type: .roster), .unexpectedObjectType),
    (try resets.signed(fleetID: Fixture.otherFleet), .wrongFleet),
    (try resets.signed(epoch: 0), .staleEpoch),
    (try resets.signed(rosterVersion: 2), .rosterStale),
  ]
  for (encoded, rejection) in refused {
    #expect(throws: ClockResetRejection.object(rejection)) { try resets.verify(encoded) }
  }
  _ = try resets.verify(try resets.signed(lifetime: 300))
}

/// Its times are the node's to judge against its raw clock: the verifier compares none of them with its clock.
@Test(.timeLimit(.minutes(1))) func aResetsTimesAreNotJudgedByItsVerifier() throws {
  let resets = try Resets()
  _ = try resets.verify(try resets.signed(issuedAt: Fixture.now - 86_400))
  _ = try resets.verify(try resets.signed(issuedAt: Fixture.now + 86_400))
}

@Test(.timeLimit(.minutes(1))) func aResetsSignersStandingIsJudgedAtItsIssuedAt() throws {
  let resets = try Resets()
  var document = try resets.fleet.update(of: resets.current)
  document.identities[0].expires = Fixture.now
  let current = try resets.fleet.productionVerifier().verify(
    try resets.fleet.signedByVaultAndConsole(document, rosterVersion: 1, issuedAt: Fixture.now - 60),
    current: resets.current, highestEpochSeen: 1)
  let verifier = resets.verifier
  _ = try verifier.verify(
    try resets.signed(issuedAt: Fixture.now, rosterVersion: 2), current: current, highestEpochSeen: 1)
  #expect(throws: ClockResetRejection.object(.signerExpired)) {
    try verifier.verify(
      try resets.signed(issuedAt: Fixture.now + 1, rosterVersion: 2), current: current, highestEpochSeen: 1)
  }
}

@Test(.timeLimit(.minutes(1))) func aResetsBodyIsStrictAndKeepsItsRules() throws {
  let resets = try Resets()
  let bodies: [(String, ClockResetRejection)] = [
    (#"{"node_id":"worker-1","replaces_high_water":1,"reason":"x","note":"y"}"#, .body(.unknownField)),
    (#"{"node_id":"worker-1","replaces_high_water":1,"reason":null}"#, .body(.malformedBody)),
    (
      #"{"node_id":"worker-1","node_id":"worker-1","replaces_high_water":1,"reason":"x"}"#,
      .body(.duplicateMemberName)
    ),
    (#"{"node_id":"worker-1","replaces_high_water":1.0,"reason":"x"}"#, .body(.nonIntegerNumber)),
    (#"{"node_id":"worker-1","reason":"x"}"#, .body(.malformedBody)),
    (#"{"node_id":"worker 1","replaces_high_water":1,"reason":"x"}"#, .invalidBody),
    (#"{"node_id":"worker-1","replaces_high_water":-1,"reason":"x"}"#, .invalidBody),
    (#"{"node_id":"worker-1","replaces_high_water":9007199254740992,"reason":"x"}"#, .invalidBody),
    (#"{"node_id":"worker-1","replaces_high_water":1,"reason":""}"#, .invalidBody),
    (#"{"node_id":"worker-1","replaces_high_water":1,"reason":"line\nbreak"}"#, .invalidBody),
    (#"{"node_id":"worker-1","replaces_high_water":1,"reason":"café"}"#, .invalidBody),
  ]
  for (body, rejection) in bodies {
    #expect(throws: rejection, "\(body)") { try resets.verify(try resets.signed(body: Data(body.utf8))) }
  }
  let longest = String(repeating: "r", count: ClockResetBody.maximumReasonCount)
  _ = try resets.verify(try resets.signed(reason: longest))
  #expect(throws: ClockResetRejection.invalidBody) {
    try resets.verify(try resets.signed(reason: longest + "r"))
  }
  _ = try resets.verify(try resets.signed(replaces: 9_007_199_254_740_991))
  _ = try resets.verify(try resets.signed(replaces: 0))
}

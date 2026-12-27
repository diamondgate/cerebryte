import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

// The device's checks of the authority's response, and what it adopts.

/// A request the authority received, with what the device holds to check the answer.
struct AdoptionFixture {
  var harness: AuthorityHarness
  let bundle: EnrollmentBundle
  let pending: PendingEnrollment
  let replyKey: PrekeyPrivateKey
  /// The genesis and a successor listing the device: the chain a response answers by default, and the device catches
  /// up.
  let defaultChain: [Data]

  init(trust: Fleet.Trust = .production, minimal: Bool = false) throws {
    harness = try AuthorityHarness(trust: trust, minimal: minimal)
    bundle = try harness.issue()
    replyKey = try PrekeyPrivateKey()
    pending = try harness.device(bundle, replyKey: replyKey)
    _ = try harness.receive(pending)
    let genesis = harness.genesis
    let listing = Self.listing(of: pending)
    defaultChain = [
      genesis.encoded, try harness.fleet.successor(of: genesis) { $0.identities.append(listing) }.encoded,
    ]
  }

  var fleet: Fleet { harness.fleet }
  var genesis: VerifiedRoster { harness.genesis }

  /// Opens `response`, then adopts it after catching up `chain` (``defaultChain`` unless given).
  func adopt(_ response: Data, chain: [Data]? = nil, replyKey: PrekeyPrivateKey? = nil) -> Result<
    EnrollmentAdoption, EnrollmentResponseRejection
  > {
    do {
      let opened = try pending.open(response, replyKey: replyKey ?? self.replyKey, clock: fleet.clock)
      return .success(try opened.adopt(chain: chain ?? defaultChain, clock: fleet.clock))
    } catch {
      return .failure(error)
    }
  }

  func refusal(
    of response: Data, chain: [Data]? = nil, replyKey: PrekeyPrivateKey? = nil
  ) -> EnrollmentResponseRejection? {
    adopt(response, chain: chain, replyKey: replyKey).refusal
  }

  /// A response naming the last roster of `chain` and the refusal of it when the device catches up `chain`.
  func refusal(answering chain: [Data]) throws -> EnrollmentResponseRejection? {
    refusal(of: try response(rosters: chain), chain: chain)
  }

  /// The device as the head of a chain lists it by default.
  var listing: RosterIdentity { Self.listing(of: pending) }

  private static func listing(of pending: PendingEnrollment) -> RosterIdentity {
    RosterIdentity(
      id: AuthorityFixture.deviceID, kind: .node, owner: "operator", identityKey: pending.claim.identityKey,
      presenceKey: nil, deviceClass: "mac", labels: [],
      bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
      status: .active, expires: nil, capacityCaps: Fleet.defaultCaps)
  }

  /// A chain of the fleet's genesis and one successor with `change`, signed as the fleet signs.
  func chain(_ change: (inout RosterDocument) -> Void) throws -> [Data] {
    [genesis.encoded, try fleet.successor(of: genesis, change).encoded]
  }

  /// A checkpoint naming `roster`, signed by `signer` with `key` (the authority's by default), at `issuedAt`.
  func checkpoint(
    naming roster: Data, signer: SignerReference? = nil, key: (any CompositeSigningKey)? = nil,
    issuedAt: Int64? = nil
  ) throws -> Data {
    let object = try SignedObject(parsing: roster)
    // Read as Codable reads it, a member the model does not define ignored, so that a checkpoint can name a roster
    // for a newer engine.
    let document = try JSONDecoder().decode(RosterDocument.self, from: object.body)
    let signer = signer ?? AuthorityHarness.signer(fleet).reference
    let issued = issuedAt ?? fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .rosterCheckpoint,
      fleetID: Fleet.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued,
      expiresAt: issued + 300, epoch: document.epoch, rosterVersion: document.version, signer: signer,
      audience: RosterVerifier.audience)
    return try SignedObject.sign(
      header: header, body: JSONEncoder().encode(CheckpointBody(rosterHash: object.contentHash)),
      signers: [.identity(signer, key ?? AuthorityHarness.signer(fleet).identityKey)]
    ).encoded
  }

  /// A response answering this request, each part overridable, signed and sealed as the authority would: it names
  /// the last roster of `rosters` (``defaultChain`` unless given), with a checkpoint of it unless one is given.
  func response(
    trust: ResponseTrust? = nil, id: String = AuthorityFixture.deviceID, rosters: [Data]? = nil,
    checkpoint: Data? = nil, requestID: UUID? = nil, requestHash: Data? = nil, signer: SignerReference? = nil,
    key: (any CompositeSigningKey)? = nil, presence: (any CompositeSigningKey)? = nil, plaintext: Data? = nil,
    sealedTo replyKey: Data? = nil, alsoTo stray: SealRecipient? = nil
  ) throws -> Data {
    let signer = signer ?? AuthorityHarness.signer(fleet).reference
    let key = key ?? AuthorityHarness.signer(fleet).identityKey
    let encoded: Data
    if let plaintext {
      encoded = plaintext
    } else {
      let roster = (rosters ?? defaultChain).last ?? Data()
      encoded = try JSONEncoder().encode(
        EnrollmentResponsePlaintext(
          trust: trust ?? defaultTrust(), id: id, roster: roster,
          checkpoint: try checkpoint ?? (roster.isEmpty ? Data() : self.checkpoint(naming: roster))))
    }
    let uniqueID = SignedObjectHeader.newUniqueID()
    let reply = try #require(
      SealRecipient(
        id: AuthorityFixture.deviceID, prekeyID: pending.requestID,
        publicKey: replyKey ?? pending.claim.replyKey))
    let sealed = try SealedBox.seal(
      encoded, to: [reply] + (stray.map { [$0] } ?? []),
      binding: EnrollmentResponse.binding(fleetID: Fleet.fleetID, signer: signer, uniqueID: uniqueID))
    let body = try JSONEncoder().encode(
      EnrollmentResponseBody(
        requestID: requestID ?? pending.requestID, requestHash: requestHash ?? pending.claim.hash,
        sealed: sealed))
    let issued = fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .enrollmentResponse,
      fleetID: Fleet.fleetID, uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + 3600, epoch: 1,
      rosterVersion: 2, signer: signer, presenceSigner: presence.map { _ in signer },
      audience: EnrollmentResponse.audience)
    let signers = [ObjectSigner.identity(signer, key)] + (presence.map { [.presence(signer, $0)] } ?? [])
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  /// A chain whose second roster lists the device and gives the vault node's id another identity key.
  func chainRekeyingTheVaultNode() throws -> [Data] {
    let listing = listing
    let otherKey = try AuthorityFixture.otherKey.get().publicKey.rawRepresentation
    return try chain { document in
      document.identities.append(listing)
      guard let index = document.identities.firstIndex(where: { $0.id == Fleet.vault }) else { return }
      document.identities[index].identityKey.publicKey = otherKey
    }
  }

  /// A chain whose second roster adds a console `console-2`, and whose third adds the device under that console's
  /// presence signature rather than the fingerprinted console's.
  func chainUnderAnotherConsole() throws -> [Data] {
    let otherConsole = try AuthorityFixture.otherKey.get()
    let consoleIdentity = try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation
    let otherPresence = otherConsole.publicKey.rawRepresentation
    return try chain(addingDeviceUnder: "console-2", key: otherConsole) { document in
      document.identities.append(
        RosterIdentity(
          id: "console-2", kind: .console, owner: "operator",
          identityKey: RosterPublicKey(publicKey: consoleIdentity, protection: AuthorityFixture.hardware),
          presenceKey: RosterPublicKey(publicKey: otherPresence, protection: AuthorityFixture.hardware),
          deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil))
    }
  }

  /// A chain whose second roster gives the fingerprinted console another presence key, and whose third adds the
  /// device under that key: the console's id is the same, its key is not.
  func chainUnderAReplacedConsoleKey() throws -> [Data] {
    let replacement = try AuthorityFixture.otherKey.get()
    let raw = replacement.publicKey.rawRepresentation
    return try chain(addingDeviceUnder: Fleet.console, key: replacement) { document in
      guard let index = document.identities.firstIndex(where: { $0.id == Fleet.console }) else { return }
      document.identities[index].presenceKey?.publicKey = raw
    }
  }

  /// The genesis; a second roster with `change`, signed as the fleet signs; and a third adding the device, signed by
  /// the vault node and by `console` with `consoleKey`.
  private func chain(
    addingDeviceUnder console: String, key consoleKey: any CompositeSigningKey,
    after change: (inout RosterDocument) -> Void
  ) throws -> [Data] {
    let second = try fleet.successor(of: genesis, change)
    var third = second.document
    third.version = 3
    third.previousHash = second.contentHash
    third.identities.append(listing)
    return [genesis.encoded, second.encoded, try signed(third, replacing: 2, by: console, key: consoleKey)]
  }

  /// `document` as a successor of the roster at `version`, signed by the vault node and by `console` with
  /// `consoleKey`, without verifying it as ``Fleet/successor(of:_:)`` would.
  func signed(
    _ document: RosterDocument, replacing version: UInt64, by console: String,
    key consoleKey: any CompositeSigningKey
  ) throws -> Data {
    try signed(body: JSONEncoder().encode(document), replacing: version, by: console, key: consoleKey)
  }

  /// The default chain's head as a newer engine might write it: needing engine `minimum`, with a member this engine
  /// does not know, signed as the fleet signs.
  func headForANewerEngine(minimum: String) throws -> Data {
    var head = genesis.document
    head.version = 2
    head.previousHash = genesis.contentHash
    head.minimumEngineVersion = minimum
    head.identities.append(listing)
    var json = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(head)) as? [String: Any])
    json["future_rule"] = true
    return try signed(
      body: JSONSerialization.data(withJSONObject: json), replacing: 1, by: Fleet.console,
      key: fleet.consolePresenceKey)
  }

  private func signed(
    body: Data, replacing version: UInt64, by console: String, key consoleKey: any CompositeSigningKey
  ) throws -> Data {
    let issued = fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster,
      fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 3600, epoch: 1,
      rosterVersion: version, signer: .rosterKey(Fleet.vault), presenceSigner: .rosterKey(console),
      audience: RosterVerifier.audience)
    return try SignedObject.sign(
      header: header, body: body,
      signers: [
        .identity(.rosterKey(Fleet.vault), fleet.key(Fleet.vault)),
        .presence(.rosterKey(console), consoleKey),
      ]
    ).encoded
  }

  func defaultTrust() throws -> ResponseTrust { try #require(ResponseTrust(fleet.fleetTrust)) }

  /// The claim the device sent, with its bytes: made again from its fields and the bundle's token, which the
  /// device's own record does not keep.
  func sentClaim() throws -> EncodedClaim {
    let claim = pending.claim
    let sent = EncodedClaim(
      fleetID: claim.fleetID, authorityKeyHash: claim.authorityKeyHash, requestID: claim.requestID,
      token: bundle.token, kind: claim.kind, id: claim.id, identityKey: claim.identityKey,
      presenceKey: claim.presenceKey, replyKey: claim.replyKey, confirmation: claim.confirmation,
      supersedes: claim.supersedes)
    try #require(sent.claim == claim)
    return sent
  }
}

@Test(.timeLimit(.minutes(1))) func theDeviceAdoptsAnApprovedResponseOnceCaughtUp() throws {
  for trust in [Fleet.Trust.production, .development] {
    var fixture = try AdoptionFixture(trust: trust)
    let approval = try fixture.harness.approve(fixture.pending)
    let chain = [fixture.genesis.encoded, approval.roster.encoded]
    let opened = try fixture.pending.open(
      approval.response, replyKey: fixture.replyKey, clock: fixture.fleet.clock)
    #expect(opened.id == AuthorityFixture.deviceID)
    #expect(opened.rosterVersion == approval.roster.rosterVersion)
    let adoption = try fixture.adopt(approval.response, chain: chain).get()
    #expect(adoption.id == AuthorityFixture.deviceID)
    #expect(
      adoption.rosters.map(\.contentHash) == [fixture.genesis.contentHash, approval.roster.contentHash])
    #expect(ResponseTrust(adoption.trust) == ResponseTrust(fixture.fleet.fleetTrust))
    #expect(adoption.trust.fleetID == Fleet.fleetID)
    #expect(adoption.rosters.allSatisfy { $0.acceptedUnderDevelopmentKey == (trust == .development) })
  }
}

/// A device older than a roster of the chain asks for adopts nothing.
@Test(.timeLimit(.minutes(1))) func aChainWithARosterForANewerEngineIsRefused() throws {
  let fixture = try AdoptionFixture()
  var next = fixture.genesis.document
  next.version = 2
  next.previousHash = fixture.genesis.contentHash
  next.minimumEngineVersion = "999.0.0"
  next.identities.append(fixture.listing)
  let newer = try fixture.signed(
    next, replacing: 1, by: Fleet.console, key: fixture.fleet.consolePresenceKey)
  #expect(
    try fixture.refusal(answering: [fixture.genesis.encoded, newer])
      == .roster(.engineTooOld(minimum: "999.0.0", engine: SemanticVersion.engine.description)))
}

/// A device too old for the response's roster is told so, even when that roster has a member this engine does not
/// know: its minimum is read before the rest of it, as a node reads a roster.
@Test(.timeLimit(.minutes(1))) func aResponseRosterForANewerEngineIsRefusedAsTooOld() throws {
  let fixture = try AdoptionFixture()
  let head = try fixture.headForANewerEngine(minimum: "999.0.0")
  #expect(
    fixture.refusal(of: try fixture.response(rosters: [head]), chain: [fixture.genesis.encoded, head])
      == .roster(.engineTooOld(minimum: "999.0.0", engine: SemanticVersion.engine.description)))
}

/// The roster's minimum is read only once the response's signature verified: an answer the pinned authority did not
/// sign is refused as such, whatever engine its roster needs.
@Test(.timeLimit(.minutes(1))) func aResponseRosterIsReadForItsMinimumOnlyOnceTheResponseVerifies() throws {
  let fixture = try AdoptionFixture()
  let head = try fixture.headForANewerEngine(minimum: "999.0.0")
  let forged = try fixture.response(rosters: [head], key: try AuthorityFixture.otherKey.get())
  #expect(fixture.refusal(of: forged, chain: [fixture.genesis.encoded, head]) == .signerMismatch)
}

/// A response roster whose minimum this engine meets is decoded whole, as before: a member it does not know is
/// refused.
@Test(.timeLimit(.minutes(1))) func aResponseRosterThisEngineMeetsIsStillDecodedStrictly() throws {
  let fixture = try AdoptionFixture()
  let head = try fixture.headForANewerEngine(minimum: SemanticVersion.engine.description)
  #expect(
    fixture.refusal(of: try fixture.response(rosters: [head]), chain: [fixture.genesis.encoded, head])
      == .invalidResponse)
}

/// A response roster whose minimum is not a version is refused as a node refuses it, before the rest is decoded.
@Test(.timeLimit(.minutes(1))) func aResponseRosterWithAMalformedMinimumIsRefusedAsANodeRefusesIt() throws {
  let fixture = try AdoptionFixture()
  let head = try fixture.headForANewerEngine(minimum: "0.1")
  #expect(
    fixture.refusal(of: try fixture.response(rosters: [head]), chain: [fixture.genesis.encoded, head])
      == .roster(.invalidEngineVersion))
}

/// The response carries one roster and its checkpoint, however long the fleet's history: its size does not grow with
/// the chain.
@Test(.timeLimit(.minutes(1))) func theResponseDoesNotGrowWithTheChain() throws {
  var short = try AdoptionFixture()
  let shortResponse = try short.harness.approve(short.pending).response
  var long = try AdoptionFixture()
  var chain = [long.genesis]
  for _ in 0..<5 {
    let last = try #require(chain.last)
    chain.append(try long.fleet.successor(of: last) { _ in })
  }
  let approval = try long.harness.approve(long.pending, chain: chain)
  let caughtUp = chain.map(\.encoded) + [approval.roster.encoded]
  #expect(try long.adopt(approval.response, chain: caughtUp).get().rosters.count == 7)
  #expect(abs(approval.response.count - shortResponse.count) < 4096)
}

/// The chain the device catches up must reach exactly the roster the checkpoint names; rosters after it are left for
/// the node's own catch-up.
@Test(.timeLimit(.minutes(1))) func theCaughtUpChainMustReachTheCheckpointedRoster() throws {
  let fixture = try AdoptionFixture()
  let response = try fixture.response()
  let named = try #require(fixture.defaultChain.last)
  let rival = try fixture.chain { $0.identities.append(fixture.listing) }
  #expect(fixture.refusal(of: response, chain: [fixture.genesis.encoded]) == .chainMismatch)
  #expect(fixture.refusal(of: response, chain: []) == .chainMismatch)
  #expect(fixture.refusal(of: response, chain: rival) == .chainMismatch)
  let skipping = [
    fixture.genesis.encoded, try fixture.fleet.successor(of: fixture.genesis) { $0.version += 1 }.encoded,
  ]
  #expect(fixture.refusal(of: response, chain: skipping) == .chainMismatch)

  let verifiedNamed = try fixture.fleet.fleetTrust.rosterVerifier(
    clock: fixture.fleet.clock, replayStore: InMemoryReplayStore()
  ).verify(named, current: fixture.genesis, highestEpochSeen: 1)
  let after = try fixture.fleet.successor(of: verifiedNamed) { _ in }
  let longer = fixture.defaultChain + [after.encoded]
  #expect(try fixture.adopt(response, chain: longer).get().rosters.map(\.rosterVersion) == [1, 2])
}

/// The checkpoint must be the authority's and name the response's roster; once caught up it must verify against
/// that roster. It may have expired: the response's own lifetime bounds the answer.
@Test(.timeLimit(.minutes(1))) func theCheckpointMustBeTheAuthoritysAndNameTheRoster() throws {
  let fixture = try AdoptionFixture()
  let named = try #require(fixture.defaultChain.last)
  let genesisCheckpoint = try fixture.checkpoint(naming: fixture.genesis.encoded)
  let byNode = try fixture.checkpoint(
    naming: named, signer: .rosterKey(Fleet.mac), key: fixture.fleet.key(Fleet.mac))
  let otherKey = try fixture.checkpoint(naming: named, key: AuthorityFixture.otherKey.get())
  #expect(try fixture.refusal(of: fixture.response(checkpoint: genesisCheckpoint)) == .checkpointMismatch)
  #expect(try fixture.refusal(of: fixture.response(checkpoint: byNode)) == .checkpointMismatch)
  #expect(try fixture.refusal(of: fixture.response(checkpoint: Data("x".utf8))) == .checkpointMismatch)
  #expect(
    try fixture.refusal(of: fixture.response(checkpoint: otherKey))
      == .checkpoint(.object(.invalidSignature)))
  let old = try fixture.checkpoint(naming: named, issuedAt: fixture.fleet.clock.unixSeconds - 1800)
  #expect(try fixture.refusal(of: fixture.response(checkpoint: old)) == nil)
}

/// A response the authority the bundle pinned did not sign, alone, is refused.
@Test(.timeLimit(.minutes(1))) func aResponseFromAnotherSignerIsRefused() throws {
  let fixture = try AdoptionFixture()
  let other = try AuthorityFixture.otherKey.get()
  let responses = [
    try fixture.response(key: other),
    try fixture.response(signer: .rosterKey(Fleet.mac), key: fixture.fleet.key(Fleet.mac)),
    try fixture.response(signer: .developmentKey, key: fixture.fleet.developmentKey),
    try fixture.response(presence: fixture.fleet.consolePresenceKey),
  ]
  for response in responses {
    #expect(fixture.adopt(response).refusal == .signerMismatch)
  }
  #expect(try fixture.refusal(of: fixture.response()) == nil)
}

@Test(.timeLimit(.minutes(1))) func aResponseToAnotherRequestIsRefused() throws {
  let fixture = try AdoptionFixture()
  let otherID = try fixture.response(requestID: SignedObjectHeader.newUniqueID())
  let otherClaim = try fixture.response(requestHash: Data(repeating: 0, count: 32))
  #expect(fixture.adopt(otherID).refusal == .requestMismatch)
  #expect(fixture.adopt(otherClaim).refusal == .requestMismatch)
  #expect(try fixture.refusal(of: fixture.response(), replyKey: PrekeyPrivateKey()) == .box(.unsealFailed))
}

/// AES-GCM does not commit to its key, so a response box with a second recipient is refused.
@Test(.timeLimit(.minutes(1))) func aResponseBoxWithTwoRecipientsIsRefused() throws {
  let fixture = try AdoptionFixture()
  let response = try fixture.response(alsoTo: AuthorityFixture.strayRecipient())
  #expect(fixture.adopt(response).refusal == .box(.invalidSealedPayload))
}

@Test(.timeLimit(.minutes(1))) func aResponseMustAssignTheIDAskedFor() throws {
  let fixture = try AdoptionFixture()
  #expect(try fixture.refusal(of: fixture.response(id: "mac-10")) == .idMismatch)
}

@Test(.timeLimit(.minutes(1))) func anExpiredResponseIsRefused() throws {
  let fixture = try AdoptionFixture()
  let response = try fixture.response()
  fixture.fleet.clock.advance(by: 3600 + 121)
  #expect(fixture.adopt(response).refusal == .object(.expired))
}

@Test(.timeLimit(.minutes(1))) func theTrustMustFitTheAuthority() throws {
  let production = try AdoptionFixture()
  let development = try AdoptionFixture(trust: .development)
  let other = try AuthorityFixture.otherKey.get().publicKey
  let developmentTrust = try development.defaultTrust()
  var otherDevelopmentKey = developmentTrust
  otherDevelopmentKey.developmentKey = other.rawRepresentation
  var anchorless = try production.defaultTrust()
  anchorless.genesisAnchor = nil
  var both = try production.defaultTrust()
  both.developmentKey = developmentTrust.developmentKey
  for trust in [developmentTrust, anchorless, both] {
    #expect(try production.refusal(of: production.response(trust: trust)) == .trustMismatch)
  }
  for trust in [otherDevelopmentKey, try production.defaultTrust()] {
    #expect(try development.refusal(of: development.response(trust: trust)) == .trustMismatch)
  }
}

/// The trust the response vouches for must lead to the roster it names: a chain it does not anchor is refused, and
/// so is a response with no roster.
@Test(.timeLimit(.minutes(1))) func theChainMustVerifyFromTheTrust() throws {
  let fixture = try AdoptionFixture()
  var otherAnchor = try fixture.defaultTrust()
  otherAnchor.genesisAnchor?.vaultNodeKey = try AuthorityFixture.otherKey.get().publicKey.rawRepresentation
  #expect(
    try fixture.refusal(of: fixture.response(trust: otherAnchor)) == .roster(.object(.invalidSignature)))
  let chain = fixture.defaultChain
  #expect(try fixture.refusal(of: fixture.response(), chain: [chain[1]]) == .roster(.object(.rosterStale)))
  #expect(try fixture.refusal(of: fixture.response(), chain: [chain[1], chain[0]]) != nil)
  #expect(try fixture.refusal(of: fixture.response(rosters: [])) == .invalidResponse)
  #expect(try fixture.refusal(of: fixture.response(plaintext: Data("{}".utf8))) == .invalidResponse)
}

/// The roster that adds the device must list it exactly as it asked: its kind, its keys and their protection,
/// active.
@Test(.timeLimit(.minutes(1))) func theRosterMustListTheDeviceExactly() throws {
  let fixture = try AdoptionFixture()
  let listing = fixture.listing
  func listed(_ change: (inout RosterIdentity) -> Void) -> RosterIdentity {
    var identity = listing
    change(&identity)
    return identity
  }
  let otherKey = try AuthorityFixture.otherKey.get().publicKey.rawRepresentation
  let presence = try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation
  let wrong = [
    listed { $0.identityKey.publicKey = otherKey },
    listed { $0.identityKey.protection = AuthorityFixture.software },
    listed { $0.presenceKey = RosterPublicKey(publicKey: presence, protection: AuthorityFixture.hardware) },
    listed {
      $0.kind = .agent
      $0.capacityCaps = nil
      $0.bindings = [RoleBinding(role: "agent", scope: nil, expires: nil)]
    },
    listed { $0.status = .suspended },
    listed { $0.expires = Fleet.start - 1 },
    listed { $0.id = "mac-10" },
  ]
  for identity in wrong {
    #expect(
      try fixture.refusal(answering: fixture.chain { $0.identities.append(identity) }) == .deviceNotListed)
  }
  #expect(try fixture.refusal(answering: [fixture.genesis.encoded]) == .deviceNotListed)
}

/// In production the roster that adds the device must still name the responding key as an active vault node.
@Test(.timeLimit(.minutes(1))) func theResponderMustBeAVaultNodeOfTheRoster() throws {
  let fixture = try AdoptionFixture()
  let listing = fixture.listing
  let moved = try fixture.chain { document in
    document.identities.append(listing)
    document.vaultNodes = [Fleet.mac]
  }
  let suspended = try fixture.chain { document in
    document.identities.append(listing)
    document.vaultNodes.append(Fleet.mac)
    document.identities[0].status = .suspended
  }
  for rosters in [moved, suspended, try fixture.chainRekeyingTheVaultNode()] {
    #expect(try fixture.refusal(answering: rosters) == .authorityNotVaultNode)
  }
}

/// The roster that added the device must carry the presence signature of the console whose key the device's words
/// showed, not another console's.
@Test(.timeLimit(.minutes(1))) func theDeviceMustBeAddedUnderTheFingerprintedConsole() throws {
  let fixture = try AdoptionFixture()
  for rosters in [try fixture.chainUnderAnotherConsole(), try fixture.chainUnderAReplacedConsoleKey()] {
    #expect(try fixture.refusal(answering: rosters) == .consoleMismatch)
  }
}

/// A response is at most 4 MiB: the authority sends none larger and the device reads none larger.
@Test(.timeLimit(.minutes(1))) func aResponseIsBoundedInSize() throws {
  #expect(EnrollmentResponse.maximumCount == 4_194_304)
  var fixture = try AdoptionFixture()
  let harness = fixture.harness
  fixture.harness.authority = try EnrollmentAuthority(
    trust: harness.fleet.fleetTrust, signer: AuthorityHarness.signer(harness.fleet),
    clock: harness.fleet.clock,
    ledger: harness.authority.ledger, maximumResponseCount: 1024)
  #expect(fixture.harness.approving(fixture.pending).refusal == .responseTooLarge)
  #expect(fixture.harness.authority.ledger.requests.map(\.state) == [.pending])

  fixture.harness.authority = harness.authority
  let response = try fixture.harness.approve(fixture.pending).response
  func open(within maximum: Int) -> EnrollmentResponseRejection? {
    do {
      _ = try OpenedEnrollmentResponse.open(
        response, authority: fixture.pending.authority, claim: fixture.pending.claim,
        replyKey: fixture.replyKey, clock: fixture.fleet.clock, maximumCount: maximum)
      return nil
    } catch {
      return error
    }
  }
  #expect(open(within: response.count - 1) == .tooLarge)
  #expect(open(within: response.count) == nil)
}

@Test(.timeLimit(.minutes(1))) func responseReasonsAreStable() {
  let reasons: [(EnrollmentResponseRejection, String)] = [
    (.tooLarge, "response_too_large"),
    (.object(.expired), "expired"), (.signerMismatch, "response_signer_mismatch"),
    (.body(.unknownField), "unknown_field"), (.requestMismatch, "request_mismatch"),
    (.box(.unsealFailed), "payload_unseal_failed"), (.invalidResponse, "invalid_response"),
    (.idMismatch, "id_mismatch"), (.trustMismatch, "trust_mismatch"), (.roster(.chainBroken), "chain_broken"),
    (.authorityNotVaultNode, "authority_not_vault_node"), (.deviceNotListed, "device_not_listed"),
    (.consoleMismatch, "console_mismatch"), (.checkpointMismatch, "checkpoint_mismatch"),
    (.chainMismatch, "chain_mismatch"), (.checkpoint(.rosterMismatch), "roster_mismatch"),
  ]
  for (rejection, reason) in reasons { #expect(rejection.reason == reason) }
}

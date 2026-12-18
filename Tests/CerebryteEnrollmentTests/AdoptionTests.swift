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

  init(trust: Fleet.Trust = .production, minimal: Bool = false) throws {
    harness = try AuthorityHarness(trust: trust, minimal: minimal)
    bundle = try harness.issue()
    replyKey = try PrekeyPrivateKey()
    pending = try harness.device(bundle, replyKey: replyKey)
    _ = try harness.receive(pending)
  }

  var fleet: Fleet { harness.fleet }
  var genesis: VerifiedRoster { harness.genesis }

  func adopt(_ response: Data, replyKey: PrekeyPrivateKey? = nil) -> Result<
    EnrollmentAdoption, EnrollmentResponseRejection
  > {
    do {
      return .success(try pending.adopt(response, replyKey: replyKey ?? self.replyKey, clock: fleet.clock))
    } catch {
      return .failure(error)
    }
  }

  func refusal(of response: Data, replyKey: PrekeyPrivateKey? = nil) -> EnrollmentResponseRejection? {
    adopt(response, replyKey: replyKey).refusal
  }

  /// The device as the head of a chain lists it by default.
  var listing: RosterIdentity {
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

  /// A response answering this request, each part overridable, signed and sealed as the authority would.
  func response(
    trust: ResponseTrust? = nil, id: String = AuthorityFixture.deviceID, rosters: [Data]? = nil,
    requestID: UUID? = nil, requestHash: Data? = nil, signer: SignerReference? = nil,
    key: (any CompositeSigningKey)? = nil, presence: (any CompositeSigningKey)? = nil, plaintext: Data? = nil,
    sealedTo replyKey: Data? = nil, alsoTo stray: SealRecipient? = nil
  ) throws -> Data {
    let signer = signer ?? AuthorityHarness.signer(fleet).reference
    let key = key ?? AuthorityHarness.signer(fleet).identityKey
    let encoded: Data
    if let plaintext {
      encoded = plaintext
    } else {
      let rosters = try rosters ?? chain { $0.identities.append(listing) }
      encoded = try JSONEncoder().encode(
        EnrollmentResponsePlaintext(trust: trust ?? defaultTrust(), id: id, rosters: rosters))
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
    let issued = fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster,
      fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 3600, epoch: 1,
      rosterVersion: 2, signer: .rosterKey(Fleet.vault), presenceSigner: .rosterKey(console),
      audience: RosterVerifier.audience)
    let signed = try SignedObject.sign(
      header: header, body: JSONEncoder().encode(third),
      signers: [
        .identity(.rosterKey(Fleet.vault), fleet.key(Fleet.vault)),
        .presence(.rosterKey(console), consoleKey),
      ]
    ).encoded
    return [genesis.encoded, second.encoded, signed]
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

@Test(.timeLimit(.minutes(1))) func theDeviceAdoptsAnApprovedResponse() throws {
  for trust in [Fleet.Trust.production, .development] {
    var fixture = try AdoptionFixture(trust: trust)
    let approval = try fixture.harness.approve(fixture.pending)
    let adoption = try fixture.adopt(approval.response).get()
    #expect(adoption.id == AuthorityFixture.deviceID)
    #expect(
      adoption.rosters.map(\.contentHash) == [fixture.fleet.roster.contentHash, approval.roster.contentHash])
    #expect(ResponseTrust(adoption.trust) == ResponseTrust(fixture.fleet.fleetTrust))
    #expect(adoption.trust.fleetID == Fleet.fleetID)
    #expect(adoption.rosters.allSatisfy { $0.acceptedUnderDevelopmentKey == (trust == .development) })
  }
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

/// The trust the response vouches for must lead to its head: a chain it does not anchor is refused, and so is a
/// response with no chain.
@Test(.timeLimit(.minutes(1))) func theChainMustVerifyFromTheTrust() throws {
  let fixture = try AdoptionFixture()
  var otherAnchor = try fixture.defaultTrust()
  otherAnchor.genesisAnchor?.vaultNodeKey = try AuthorityFixture.otherKey.get().publicKey.rawRepresentation
  #expect(
    try fixture.refusal(of: fixture.response(trust: otherAnchor)) == .roster(.object(.invalidSignature)))
  let chain = try fixture.chain { $0.identities.append(fixture.listing) }
  #expect(try fixture.refusal(of: fixture.response(rosters: [chain[1]])) == .roster(.object(.rosterStale)))
  #expect(try fixture.refusal(of: fixture.response(rosters: [chain[1], chain[0]])) != nil)
  #expect(try fixture.refusal(of: fixture.response(rosters: [])) == .invalidResponse)
  #expect(try fixture.refusal(of: fixture.response(plaintext: Data("{}".utf8))) == .invalidResponse)
}

/// The head must list the device exactly as it asked: its kind, its keys and their protection, active.
@Test(.timeLimit(.minutes(1))) func theHeadMustListTheDeviceExactly() throws {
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
    let response = try fixture.response(rosters: fixture.chain { $0.identities.append(identity) })
    #expect(fixture.adopt(response).refusal == .deviceNotListed, "\(identity)")
  }
}

/// In production the head must still name the responding key as an active vault node.
@Test(.timeLimit(.minutes(1))) func theResponderMustBeAVaultNodeOfTheHead() throws {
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
    #expect(try fixture.refusal(of: fixture.response(rosters: rosters)) == .authorityNotVaultNode)
  }
}

/// The roster that added the device must carry the presence signature of the console whose key the device's words
/// showed, not another console's.
@Test(.timeLimit(.minutes(1))) func theDeviceMustBeAddedUnderTheFingerprintedConsole() throws {
  let fixture = try AdoptionFixture()
  for rosters in [try fixture.chainUnderAnotherConsole(), try fixture.chainUnderAReplacedConsoleKey()] {
    #expect(try fixture.refusal(of: fixture.response(rosters: rosters)) == .consoleMismatch)
  }
}

/// A response is at most 16 MiB: the authority sends none larger and the device reads none larger.
@Test(.timeLimit(.minutes(1))) func aResponseIsBoundedInSize() throws {
  #expect(EnrollmentResponse.maximumCount == 16_777_216)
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
  func adopt(within maximum: Int) -> EnrollmentResponseRejection? {
    do {
      _ = try EnrollmentAdoption.check(
        response, authority: fixture.pending.authority, claim: fixture.pending.claim,
        replyKey: fixture.replyKey,
        clock: fixture.fleet.clock, maximumCount: maximum)
      return nil
    } catch {
      return error
    }
  }
  #expect(adopt(within: response.count - 1) == .tooLarge)
  #expect(adopt(within: response.count) == nil)
}

@Test(.timeLimit(.minutes(1))) func responseReasonsAreStable() {
  let reasons: [(EnrollmentResponseRejection, String)] = [
    (.tooLarge, "response_too_large"),
    (.object(.expired), "expired"), (.signerMismatch, "response_signer_mismatch"),
    (.body(.unknownField), "unknown_field"), (.requestMismatch, "request_mismatch"),
    (.box(.unsealFailed), "payload_unseal_failed"), (.invalidResponse, "invalid_response"),
    (.idMismatch, "id_mismatch"), (.trustMismatch, "trust_mismatch"), (.roster(.chainBroken), "chain_broken"),
    (.authorityNotVaultNode, "authority_not_vault_node"), (.deviceNotListed, "device_not_listed"),
    (.consoleMismatch, "console_mismatch"),
  ]
  for (rejection, reason) in reasons { #expect(rejection.reason == reason) }
}

import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment
@testable import CerebryteProtocol

// The authority: tokens, receiving requests, approval into the next roster, and the response. Production runs use
// the fleet's throwaway vault-node and console keys as the injected signer.

/// An authority over a test fleet, with the device's side alongside.
struct AuthorityHarness {
  let fleet: Fleet
  /// The roster the authority holds: the fleet's genesis, or one listing only the authority and its console.
  let genesis: VerifiedRoster
  var authority: EnrollmentAuthority
  /// The authority's prekey, as its owner stores it apart from the ledger, and the object it published for it.
  let prekey: PrekeyPrivateKey
  let prekeyObject: Data

  /// - Parameter minimal: start from a genesis listing only the vault node and console, or the development key's
  ///   fleet with no identities, to keep vectors small.
  init(trust: Fleet.Trust = .production, minimal: Bool = false) throws {
    fleet = try Fleet(trust: trust)
    genesis = minimal ? try Self.minimalGenesis(of: fleet) : fleet.roster
    authority = try EnrollmentAuthority(
      trust: fleet.fleetTrust, signer: Self.signer(fleet), clock: fleet.clock)
    prekey = try PrekeyPrivateKey()
    prekeyObject = try authority.publishPrekey(prekey, current: genesis)
  }

  /// The fleet's genesis roster with only the identities an authority needs, signed and checked as the fleet's own.
  private static func minimalGenesis(of fleet: Fleet) throws -> VerifiedRoster {
    var document = fleet.roster.document
    document.identities.removeAll { ![Fleet.vault, Fleet.console].contains($0.id) }
    let production = fleet.trust == .production
    let signer: SignerReference = production ? .rosterKey(Fleet.vault) : .developmentKey
    let issued = fleet.clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster,
      fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 3600, epoch: 1,
      rosterVersion: 0, signer: signer, presenceSigner: production ? .rosterKey(Fleet.console) : nil,
      audience: RosterVerifier.audience)
    let signers: [ObjectSigner] =
      production
      ? [
        .identity(signer, fleet.key(Fleet.vault)),
        .presence(.rosterKey(Fleet.console), fleet.consolePresenceKey),
      ]
      : [.identity(signer, fleet.developmentKey)]
    let encoded = try SignedObject.sign(
      header: header, body: JSONEncoder().encode(document), signers: signers
    )
    .encoded
    return try fleet.fleetTrust.rosterVerifier(clock: fleet.clock, replayStore: InMemoryReplayStore()).verify(
      encoded, current: nil, highestEpochSeen: 0)
  }

  static func signer(_ fleet: Fleet) -> EnrollmentSigner {
    fleet.trust == .production
      ? .vaultNode(
        Fleet.vault, identityKey: fleet.key(Fleet.vault), console: Fleet.console,
        consolePresenceKey: fleet.consolePresenceKey)
      : .development(fleet.developmentKey)
  }

  var authorityKey: CompositePublicKey {
    fleet.trust == .production ? fleet.key(Fleet.vault).publicKey : fleet.developmentKey.publicKey
  }

  mutating func issue(
    _ grant: EnrollmentGrant = AuthorityFixture.grant(), chain: [VerifiedRoster]? = nil
  ) throws -> EnrollmentBundle {
    try issuing(grant, chain: chain).get()
  }

  /// The device's request under `bundle`, as a device prepares it after checking the served prekey.
  func device(
    _ bundle: EnrollmentBundle, prekey: Data? = nil, id: String = AuthorityFixture.deviceID,
    kind: IdentityKind = .node,
    key: (any CompositeSigningKey)? = nil, protection: KeyProtection = AuthorityFixture.hardware,
    presence: EnrollmentKey? = nil, confirmation: EnrollmentConfirmation = .localConsole,
    superseding: (id: String, key: any CompositeSigningKey)? = nil, replyKey: PrekeyPrivateKey
  ) throws -> PendingEnrollment {
    let authority = try AuthorityPrekey.check(
      prekey ?? prekeyObject, authorityKey: authorityKey.rawRepresentation, bundle: bundle, clock: fleet.clock
    )
    return try PendingEnrollment(
      bundle: bundle, authority: authority, kind: kind, id: id,
      identityKey: EnrollmentKey(signer: key ?? AuthorityFixture.deviceKey.get(), protection: protection),
      presenceKey: presence, replyKey: replyKey, confirmation: confirmation, superseding: superseding)
  }

  mutating func receive(_ pending: PendingEnrollment) throws -> PendingApproval {
    try receiving(pending.envelope.encoded).get()
  }

  mutating func receiving(
    _ encoded: Data, chain: [VerifiedRoster]? = nil
  ) -> Result<PendingApproval, EnrollmentAuthorityError> {
    do {
      return .success(try authority.receive(encoded, chain: chain ?? [genesis]))
    } catch {
      return .failure(error)
    }
  }

  mutating func receiving(
    _ pending: PendingEnrollment, chain: [VerifiedRoster]? = nil
  ) -> Result<PendingApproval, EnrollmentAuthorityError> {
    receiving(pending.envelope.encoded, chain: chain)
  }

  /// Approves `pending` as `grant` (the default token grant), typing the device's last two groups unless told
  /// otherwise.
  mutating func approve(
    _ pending: PendingEnrollment, grant: EnrollmentGrant = AuthorityFixture.grant(), typed: String? = nil,
    chain: [VerifiedRoster]? = nil
  ) throws -> EnrollmentApproval {
    try approving(pending, grant: grant, typed: typed, chain: chain).get()
  }

  mutating func approving(
    _ pending: PendingEnrollment, grant: EnrollmentGrant = AuthorityFixture.grant(), typed: String? = nil,
    chain: [VerifiedRoster]? = nil
  ) -> Result<EnrollmentApproval, EnrollmentAuthorityError> {
    do {
      return .success(
        try authority.approve(
          pending.requestID, typedWords: typed ?? pending.fingerprint.typedWords.joined(separator: " "),
          grant: grant, chain: chain ?? [genesis]))
    } catch {
      return .failure(error)
    }
  }

  mutating func issuing(
    _ grant: EnrollmentGrant, addressHint: String = "127.0.0.1:7600", chain: [VerifiedRoster]? = nil
  ) -> Result<EnrollmentBundle, EnrollmentAuthorityError> {
    do {
      return .success(try authority.issue(grant, addressHint: addressHint, chain: chain ?? [genesis]))
    } catch {
      return .failure(error)
    }
  }

  mutating func denying(_ requestID: UUID) -> Result<Void, EnrollmentAuthorityError> {
    do {
      return .success(try authority.deny(requestID))
    } catch {
      return .failure(error)
    }
  }

  mutating func publishing(lifetime: Int64) throws -> Result<Data, EnrollmentAuthorityError> {
    let key = try PrekeyPrivateKey()
    do {
      return .success(try authority.publishPrekey(key, lifetime: lifetime, current: genesis))
    } catch {
      return .failure(error)
    }
  }

  /// Issues `grant`, sends a request for it and receives it.
  mutating func pending(
    _ grant: EnrollmentGrant = AuthorityFixture.grant(),
    protection: KeyProtection = AuthorityFixture.hardware,
    confirmation: EnrollmentConfirmation = .localConsole, key: (any CompositeSigningKey)? = nil
  ) throws -> (PendingEnrollment, PendingApproval, PrekeyPrivateKey) {
    let replyKey = try PrekeyPrivateKey()
    let pending = try device(
      issue(grant), id: grant.id, kind: grant.kind, key: key, protection: protection,
      confirmation: confirmation,
      replyKey: replyKey)
    return (pending, try receive(pending), replyKey)
  }
}

// MARK: - Approval

@Test(.timeLimit(.minutes(1))) func anApprovalAddsTheIdentityToTheNextRoster() throws {
  for trust in [Fleet.Trust.production, .development] {
    var harness = try AuthorityHarness(trust: trust)
    let (pending, waiting, _) = try harness.pending()
    #expect(waiting.requestID == pending.requestID && waiting.grant == AuthorityFixture.grant())
    #expect(waiting.fingerprint.words == Array(pending.fingerprint.words.prefix(6)))
    #expect(waiting.replacement == nil && !waiting.ceilingApplies)
    let approval = try harness.approve(pending)

    let roster = approval.roster
    #expect(roster.rosterVersion == 2 && roster.document.previousHash == harness.fleet.roster.contentHash)
    let added = try #require(roster.document.identities.last)
    #expect(added.id == AuthorityFixture.deviceID && added.kind == .node && added.status == .active)
    #expect(added.identityKey == pending.claim.identityKey && added.presenceKey == nil)
    #expect(added.capacityCaps == Fleet.defaultCaps && added.labels == ["apple-silicon", "macos"])
    #expect(roster.document.identities.dropLast() == harness.fleet.roster.document.identities[...])
    let header = try SignedObject(parsing: roster.encoded).header
    if trust == .production {
      #expect(header.signer == .rosterKey(Fleet.vault) && header.presenceSigner == .rosterKey(Fleet.console))
    } else {
      #expect(header.signer == .developmentKey && header.presenceSigner == nil)
    }

    let checkpoint = try harness.fleet.fleetTrust.checkpointVerifier(
      clock: harness.fleet.clock, replayStore: InMemoryReplayStore()
    ).verify(approval.checkpoint, current: roster, highestEpochSeen: 1)
    #expect(checkpoint.rosterHash == roster.contentHash)
    let response = try SignedObject(parsing: approval.response)
    #expect(response.header.objectType == .enrollmentResponse && response.header.signer == header.signer)
  }
}

/// The response box has one recipient, the request's reply key, and the request box one, the authority: AES-GCM
/// does not commit to its key, so neither box may be shared.
@Test(.timeLimit(.minutes(1))) func eachEnrollmentBoxHasOneRecipient() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let request = try SealedBox(parsing: pending.envelope.box)
  #expect(request.recipients.map(\.id) == [Fleet.vault])
  let response = try harness.approve(pending).response
  let body = try JSONDecoder().decode(
    EnrollmentResponseBody.self, from: SignedObject(parsing: response).body)
  let box = try SealedBox(parsing: body.sealed)
  #expect(box.recipients.map(\.id) == [AuthorityFixture.deviceID])
  #expect(box.recipients.map(\.prekeyID) == [pending.requestID])
}

@Test(.timeLimit(.minutes(1))) func aReplacementRevokesTheOldIdentityInTheSameRoster() throws {
  for proven in [true, false] {
    var harness = try AuthorityHarness()
    let grant = AuthorityFixture.grant(supersedes: Fleet.mac)
    let bundle = try harness.issue(grant)
    let pending = try harness.device(
      bundle, superseding: proven ? (Fleet.mac, harness.fleet.key(Fleet.mac)) : nil,
      replyKey: PrekeyPrivateKey())
    let waiting = try harness.receive(pending)
    #expect(waiting.replacement == (proven ? .provenByOldKey : .oldKeyUnavailable))
    let roster = try harness.approve(pending, grant: grant).roster
    let identities = roster.document.identities
    #expect(identities.first { $0.id == Fleet.mac }?.status == .revoked)
    #expect(identities.first { $0.id == AuthorityFixture.deviceID }?.status == .active)
  }
}

/// A replacement takes over the relay marks of the identity it supersedes, read from the head, and the old identity
/// gives them up, so the count of marked identities is unchanged (issue #215).
@Test(.timeLimit(.minutes(1))) func aReplacementCarriesTheRelayMarks() throws {
  var harness = try AuthorityHarness()
  let marked = try harness.fleet.relayRoster(
    after: harness.genesis, marks: [Fleet.mac: [.route, .push], Fleet.laptop: [.client]])
  let chain = [harness.genesis, marked]
  let grant = AuthorityFixture.grant(supersedes: Fleet.mac)
  let pending = try harness.device(harness.issue(grant, chain: chain), replyKey: PrekeyPrivateKey())
  _ = try harness.receiving(pending, chain: chain).get()
  let identities = try harness.approve(pending, grant: grant, chain: chain).roster.document.identities
  #expect(identities.first { $0.id == AuthorityFixture.deviceID }?.relay == [.route, .push])
  let old = try #require(identities.first { $0.id == Fleet.mac })
  #expect(old.status == .revoked && old.relay == nil)
  #expect(identities.first { $0.id == Fleet.laptop }?.relay == [.client])
  #expect(identities.count { $0.relay != nil } == marked.document.identities.count { $0.relay != nil })
}

/// At the cap of 256 marked identities, a replacement of a marked node is approved, and the count stays at the cap:
/// leaving the revoked identity's mark would make it 257, which every node refuses as `invalid_relay_use`.
@Test(.timeLimit(.minutes(1))) func aReplacementAtTheMarkCapKeepsTheCount() throws {
  var harness = try AuthorityHarness()
  let marked = try harness.fleet.relayRoster(after: harness.genesis, marks: [Fleet.mac: [.push]])
  let keys = try (1..<RelayAdmission.maximumIdentities).map { _ in try SoftwareCompositeSigningKey() }
  let atCap = try harness.fleet.successor(of: marked) { document in
    for (index, key) in keys.enumerated() {
      document.identities.append(
        RosterIdentity(
          id: "cap-\(index)", kind: .node, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: key.publicKey.rawRepresentation, protection: AuthorityFixture.hardware),
          presenceKey: nil, deviceClass: "mac", labels: [], bindings: [], status: .active, expires: nil,
          capacityCaps: Fleet.defaultCaps, relay: [.push]))
    }
  }
  #expect(atCap.document.identities.count { $0.relay != nil } == RelayAdmission.maximumIdentities)
  let chain = [harness.genesis, marked, atCap]
  let grant = AuthorityFixture.grant(supersedes: Fleet.mac)
  let pending = try harness.device(harness.issue(grant, chain: chain), replyKey: PrekeyPrivateKey())
  _ = try harness.receiving(pending, chain: chain).get()
  let identities = try harness.approve(pending, grant: grant, chain: chain).roster.document.identities
  #expect(identities.count { $0.relay != nil } == RelayAdmission.maximumIdentities)
  #expect(identities.first { $0.id == AuthorityFixture.deviceID }?.relay == [.push])
  #expect(identities.first { $0.id == Fleet.mac }?.relay == nil)
}

@Test(.timeLimit(.minutes(1))) func aVaultNodeGrantNamesTheIdentityInVaultNodes() throws {
  var harness = try AuthorityHarness()
  var grant = AuthorityFixture.grant()
  grant.vaultNode = true
  let (pending, _, _) = try harness.pending(grant)
  #expect(try harness.approve(pending, grant: grant).roster.document.vaultNodes == [Fleet.vault, grant.id])
}

@Test(.timeLimit(.minutes(1))) func anApprovalMayNarrowTheGrant() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  var narrowed = AuthorityFixture.grant()
  narrowed.labels = ["macos"]
  narrowed.expires = Fleet.start + 86_400
  narrowed.capacityCaps?.gpus = 0
  narrowed.bindings = [
    RoleBinding(role: "worker", scope: GrantScope(jobClasses: ["build"]), expires: Fleet.start + 3600)
  ]
  let added = try #require(harness.approve(pending, grant: narrowed).roster.document.identities.last)
  #expect(added.labels == ["macos"] && added.expires == narrowed.expires && added.capacityCaps?.gpus == 0)
  #expect(added.bindings == narrowed.bindings)
}

// MARK: - Tokens

/// Single use: a second request under a spent token is refused, whatever became of the first.
@Test(.timeLimit(.minutes(1))) func aTokenIsSpentByItsFirstRequest() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let first = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let second = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  _ = try harness.receive(first)
  let again = harness.receiving(second)
  let replayed = harness.receiving(first)
  #expect(again.refusal == .tokenUsed && replayed.refusal == .tokenUsed)
}

/// A token is open for 600 seconds after issue, through the 600th.
@Test(.timeLimit(.minutes(1))) func aTokenExpiresAfterSixHundredSeconds() throws {
  var harness = try AuthorityHarness()
  let onTime = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let late = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  harness.fleet.clock.advance(by: 600)
  _ = try harness.receive(onTime)
  harness.fleet.clock.advance(by: 1)
  let refusal = harness.receiving(late)
  #expect(refusal.refusal == .tokenExpired)
}

@Test(.timeLimit(.minutes(1))) func aRequestForATokenNeverIssuedIsRefused() throws {
  var harness = try AuthorityHarness()
  var other = try AuthorityHarness()
  let pending = try other.device(other.issue(), replyKey: PrekeyPrivateKey())
  let refusal = harness.receiving(pending)
  #expect(refusal.refusal == .noOpenToken)
}

/// A refusal after the request proves it holds the token spends it; one before does not, since anyone who has seen
/// the token id could send it.
@Test(.timeLimit(.minutes(1))) func onlyRefusalsAfterTheTokenIsProvenSpendIt() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let pending = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  let unopenable = EnrollmentEnvelope(
    tokenID: pending.envelope.tokenID, requestID: pending.requestID,
    box: Data(pending.envelope.box.dropLast()))
  let truncated = harness.receiving(unopenable.encoded.dropLast())
  let garbled = harness.receiving(unopenable.encoded)
  #expect(truncated.refusal == .request(.invalidRequest))
  #expect(garbled.refusal == .request(.box(.invalidSealedPayload)))
  let wrongKind = try harness.device(bundle, kind: .agent, replyKey: PrekeyPrivateKey())
  let mismatch = harness.receiving(wrongKind)
  let spent = harness.receiving(pending)
  #expect(mismatch.refusal == .request(.grantMismatch) && spent.refusal == .tokenUsed)

  let fresh = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let lifted = EnrollmentEnvelope(
    tokenID: fresh.envelope.tokenID, requestID: fresh.requestID, box: pending.envelope.box)
  let unsealed = harness.receiving(lifted.encoded)
  #expect(unsealed.refusal == .request(.box(.unsealFailed)))
  _ = try harness.receive(fresh)
}

@Test(.timeLimit(.minutes(1))) func aRequestIDIsHeldOnce() throws {
  var harness = try AuthorityHarness()
  let (first, _, _) = try harness.pending()
  let second = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  let reused = EnrollmentEnvelope(
    tokenID: second.envelope.tokenID, requestID: first.requestID, box: second.envelope.box)
  let refusal = harness.receiving(reused.encoded)
  #expect(refusal.refusal == .duplicateRequest)
}

@Test(.timeLimit(.minutes(1))) func issuingRefusesAGrantTheRosterCannotHold() throws {
  var harness = try AuthorityHarness()
  func with(_ change: (inout EnrollmentGrant) -> Void) -> EnrollmentGrant {
    var grant = AuthorityFixture.grant()
    change(&grant)
    return grant
  }
  let refused = [
    with { $0.id = "with space" }, with { $0.owner = "" },
    with { $0.labels = ["mac*"] },
    with { $0.bindings = [RoleBinding(role: "admin", scope: nil, expires: nil)] },
    with { $0.capacityCaps = nil }, with { $0.capacityCaps = CapacityCaps(memoryBytes: 1, cpuMillis: nil) },
    with { $0.supersedes = "mac-404" }, with { $0.supersedes = $0.id },
    with {
      $0.kind = .agent
      $0.capacityCaps = nil
      $0.vaultNode = true
    },
    with { $0.kind = .agent },
  ]
  for grant in refused {
    let refusal = harness.issuing(grant)
    #expect(refusal.refusal == .invalidGrant, "\(grant)")
  }
  let badHint = harness.issuing(AuthorityFixture.grant(), addressHint: "no hint")
  #expect(badHint.refusal == .bundle(.invalidBundle))
}

/// A supersede never drops a relay mark: a grant that cannot hold the marks of the identity it supersedes, under
/// roster.md's rule for each use, is refused before any token is issued. A kind change of an unmarked identity drops
/// nothing (issue #215).
@Test(.timeLimit(.minutes(1))) func issuingRefusesASupersedeThatWouldDropARelayMark() throws {
  var harness = try AuthorityHarness()
  let marked = try harness.fleet.relayRoster(
    after: harness.genesis,
    marks: [Fleet.mac: [.route], Fleet.otherMac: [.push], Fleet.laptop: [.client], Fleet.phone: [.client]])
  let chain = [harness.genesis, marked]
  func node(superseding id: String, vaultNode: Bool = false) -> EnrollmentGrant {
    var grant = AuthorityFixture.grant(supersedes: id)
    grant.vaultNode = vaultNode
    return grant
  }
  func device(_ kind: IdentityKind, superseding id: String) -> EnrollmentGrant {
    EnrollmentGrant(
      kind: kind, id: AuthorityFixture.deviceID, owner: "operator", deviceClass: "mac",
      bindings: [RoleBinding(role: "client", scope: nil, expires: nil)], supersedes: id)
  }
  let refused = [
    node(superseding: Fleet.laptop), node(superseding: Fleet.mac, vaultNode: true),
    device(.operatorDevice, superseding: Fleet.otherMac), device(.clientDevice, superseding: Fleet.mac),
    device(.agent, superseding: Fleet.phone), device(.console, superseding: Fleet.laptop),
  ]
  for grant in refused {
    #expect(harness.issuing(grant, chain: chain).refusal == .invalidGrant, "\(grant)")
  }
  #expect(harness.authority.ledger.tokens.isEmpty)
  let held = [
    node(superseding: Fleet.mac), node(superseding: Fleet.otherMac, vaultNode: true),
    device(.clientDevice, superseding: Fleet.laptop), device(.operatorDevice, superseding: Fleet.phone),
    device(.operatorDevice, superseding: Fleet.linux),
  ]
  for grant in held {
    #expect(harness.issuing(grant, chain: chain).refusal == nil, "\(grant)")
  }
}

/// The ids no identity may have are refused when the token is issued, as the roster would refuse them (issue #197).
@Test(.timeLimit(.minutes(1)), arguments: ["development_key", "development-key", "other"])
func issuingRefusesAReservedID(id: String) throws {
  var harness = try AuthorityHarness()
  #expect(harness.issuing(AuthorityFixture.grant(id: id)).refusal == .reservedName)
  // The grant must fit the roster first: a reserved id with a role the roster does not define is invalid_grant.
  var unfit = AuthorityFixture.grant(id: id)
  unfit.bindings = [RoleBinding(role: "admin", scope: nil, expires: nil)]
  #expect(harness.issuing(unfit).refusal == .invalidGrant)
  #expect(harness.authority.ledger.tokens.isEmpty)
}

/// An id with a `:` is refused as no id; labels, the owner and the device class keep the token grammar.
@Test(.timeLimit(.minutes(1)), arguments: ["relay:5f0c8e2a9b7d4c31a6e8f2b0d9c7a514", "mac:2", ":"])
func issuingRefusesAnIDWithAColon(id: String) throws {
  var harness = try AuthorityHarness()
  #expect(harness.issuing(AuthorityFixture.grant(id: id)).refusal == .invalidGrant)
  var grant = AuthorityFixture.grant()
  grant.owner = "development_key"
  grant.deviceClass = "mac:studio"
  grant.labels = ["other", "zone:a"]
  _ = try harness.issue(grant)
}

// MARK: - Approval refusals

/// The operator must type the device's last two groups; wrong words leave the request pending.
@Test(.timeLimit(.minutes(1))) func approvalNeedsTheDevicesLastTwoGroups() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let words = pending.fingerprint
  for typed in [words.groups[3].joined(separator: " "), words.typedWords.dropLast().joined(separator: " ")] {
    let refusal = harness.approving(pending, typed: typed)
    #expect(refusal.refusal == .fingerprintMismatch)
  }
  _ = try harness.approve(pending, typed: words.typedWords.joined(separator: "  ").uppercased())
}

/// The third wrong attempt refuses the request for good.
@Test(.timeLimit(.minutes(1))) func threeWrongAttemptsRefuseTheRequest() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let wrong = pending.fingerprint.groups[0].joined(separator: " ")
  let first = harness.approving(pending, typed: wrong)
  let second = harness.approving(pending, typed: wrong)
  let third = harness.approving(pending, typed: wrong)
  #expect(first.refusal == .fingerprintMismatch && second.refusal == .fingerprintMismatch)
  #expect(third.refusal == .fingerprintAttemptsExhausted)
  #expect(harness.approving(pending).refusal == .requestNotPending)
  #expect(harness.denying(pending.requestID).refusal == .requestNotPending)
  #expect(harness.authority.ledger.requests.map(\.state) == [.refused])
}

/// A stolen bundle: the attacker's request shows other words, so the words the device shows do not match.
@Test(.timeLimit(.minutes(1))) func anAttackersRequestDoesNotMatchTheDevicesWords() throws {
  var harness = try AuthorityHarness()
  let bundle = try harness.issue()
  let attacker = try harness.device(
    bundle, key: AuthorityFixture.otherKey.get(), replyKey: PrekeyPrivateKey())
  let device = try harness.device(bundle, replyKey: PrekeyPrivateKey())
  _ = try harness.receive(attacker)
  #expect(attacker.fingerprint != device.fingerprint)
  let refusal = harness.approving(attacker, typed: device.fingerprint.typedWords.joined(separator: " "))
  #expect(refusal.refusal == .fingerprintMismatch)
}

@Test(.timeLimit(.minutes(1))) func approvalRefusesAWiderGrant() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  var wider = AuthorityFixture.grant()
  wider.labels.append("gpu")
  let refusal = harness.approving(pending, grant: wider)
  #expect(refusal.refusal == .wideningRefused)
}

/// A request is approved through the token's 600th second, and refused from the 601st.
@Test(.timeLimit(.minutes(1))) func approvalAfterTheTokensLifetimeIsRefused() throws {
  var harness = try AuthorityHarness()
  let (onTime, _, _) = try harness.pending()
  let (late, _, _) = try harness.pending(AuthorityFixture.grant(id: "mac-10"))
  harness.fleet.clock.advance(by: 600)
  #expect(harness.approving(onTime).refusal == nil)
  harness.fleet.clock.advance(by: 1)
  #expect(harness.approving(late, grant: AuthorityFixture.grant(id: "mac-10")).refusal == .requestExpired)
}

@Test(.timeLimit(.minutes(1))) func aRequestIsApprovedOrDeniedOnce() throws {
  var harness = try AuthorityHarness()
  let (approved, _, _) = try harness.pending()
  _ = try harness.approve(approved)
  let twice = harness.approving(approved)
  let deniedAfter = harness.denying(approved.requestID)
  #expect(twice.refusal == .requestNotPending && deniedAfter.refusal == .requestNotPending)

  var grant = AuthorityFixture.grant(id: "mac-10")
  grant.labels = []
  let (denied, _, _) = try harness.pending(grant, key: AuthorityFixture.otherKey.get())
  try harness.authority.deny(denied.requestID)
  let afterDenial = harness.approving(denied, grant: grant)
  let unknown = harness.denying(SignedObjectHeader.newUniqueID())
  #expect(afterDenial.refusal == .requestNotPending && unknown.refusal == .unknownRequest)
}

@Test(.timeLimit(.minutes(1))) func approvalRefusesAChainItDoesNotHoldWhole() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let second = try harness.fleet.successor(of: harness.fleet.roster) { _ in }
  let otherSecond = try harness.fleet.successor(of: harness.fleet.roster) {
    $0.minimumEngineVersion = "0.0.1"
  }
  let otherThird = try harness.fleet.successor(of: otherSecond) { _ in }
  for chain in [
    [], [second], [harness.fleet.roster, harness.fleet.roster], [harness.fleet.roster, second, otherThird],
  ] {
    let refusal = harness.approving(pending, chain: chain)
    #expect(refusal.refusal == .chainNotHeld)
  }
}

/// The roster moved on since the token was issued.
@Test(.timeLimit(.minutes(1))) func approvalRefusesAGrantTheRosterNoLongerFits() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let phoneKey = harness.fleet.key(Fleet.phone).publicKey.rawRepresentation
  let taken = try harness.fleet.successor(of: harness.fleet.roster) { document in
    var identity = document.identities[2]
    identity.id = AuthorityFixture.deviceID
    identity.identityKey.publicKey = phoneKey
    document.identities.removeAll { $0.id == Fleet.phone }
    document.identities.append(identity)
  }
  let refusal = harness.approving(pending, chain: [harness.fleet.roster, taken])
  #expect(refusal.refusal == .idReused)
}

/// An id is never used twice: one held in any roster of the chain, and gone from the head, is refused too.
@Test(.timeLimit(.minutes(1))) func approvalRefusesAnIDAnyRosterOfTheChainHeld() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending()
  let phoneKey = harness.fleet.key(Fleet.phone).publicKey.rawRepresentation
  let held = try harness.fleet.successor(of: harness.fleet.roster) { document in
    var identity = document.identities[2]
    identity.id = AuthorityFixture.deviceID
    identity.identityKey.publicKey = phoneKey
    document.identities.removeAll { $0.id == Fleet.phone }
    document.identities.append(identity)
  }
  let removed = try harness.fleet.successor(of: held) { document in
    document.identities.removeAll { $0.id == AuthorityFixture.deviceID }
  }
  let refusal = harness.approving(pending, chain: [harness.fleet.roster, held, removed])
  #expect(refusal.refusal == .idReused)
}

/// Issue refuses a reused id too: one in the head, or in an earlier roster of the chain and gone since.
@Test(.timeLimit(.minutes(1))) func issuingRefusesAnIDAnyRosterOfTheChainHeld() throws {
  var harness = try AuthorityHarness()
  let removed = try harness.fleet.successor(of: harness.genesis) { document in
    document.identities.removeAll { $0.id == Fleet.phone }
  }
  for (id, chain) in [(Fleet.mac, [harness.genesis]), (Fleet.phone, [harness.genesis, removed])] {
    #expect(harness.issuing(AuthorityFixture.grant(id: id), chain: chain).refusal == .idReused)
  }
  #expect(harness.issuing(AuthorityFixture.grant(), chain: [harness.genesis, removed]).refusal == nil)
}

/// Nor an id a roster of the chain gave the relay: at issue, and at approval when the relay took it after the token
/// was issued, which would otherwise end the approval as `invalid_relay`.
@Test(.timeLimit(.minutes(1))) func anIDARosterOfTheChainGaveTheRelayIsRefused() throws {
  let relayID = "0123456789abcdef0123456789abcdef"
  var harness = try AuthorityHarness()
  let withRelay = try harness.fleet.successor(of: harness.genesis) { document in
    document.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"])
  }
  let withoutRelay = try harness.fleet.successor(of: withRelay) { document in document.relay = nil }
  for chain in [[harness.genesis, withRelay], [harness.genesis, withRelay, withoutRelay]] {
    #expect(harness.issuing(AuthorityFixture.grant(id: relayID), chain: chain).refusal == .idReused)
  }
  #expect(harness.issuing(AuthorityFixture.grant(), chain: [harness.genesis, withRelay]).refusal == nil)
  let grant = AuthorityFixture.grant(id: relayID)
  let (pending, _, _) = try harness.pending(grant)
  #expect(harness.approving(pending, grant: grant, chain: [harness.genesis, withRelay]).refusal == .idReused)
}

/// Approval extends a chain holding the roster the token was issued under: one at or after it, not one before it
/// or from another branch.
@Test(.timeLimit(.minutes(1))) func approvalNeedsTheRosterTheTokenWasIssuedUnder() throws {
  var harness = try AuthorityHarness()
  let second = try harness.fleet.successor(of: harness.genesis) { _ in }
  let otherSecond = try harness.fleet.successor(of: harness.genesis) { $0.minimumEngineVersion = "0.0.1" }
  let third = try harness.fleet.successor(of: second) { _ in }
  let pending = try harness.device(
    harness.issue(chain: [harness.genesis, second]), replyKey: PrekeyPrivateKey())
  _ = try harness.receive(pending)
  for chain in [[harness.genesis], [harness.genesis, otherSecond], [second, third]] {
    #expect(harness.approving(pending, chain: chain).refusal == .chainNotHeld)
  }
  #expect(harness.approving(pending, chain: [harness.genesis, second, third]).refusal == nil)
}

/// Issue and receipt hold a chain whole too: one that does not start at the first roster is refused.
@Test(.timeLimit(.minutes(1))) func issueAndReceiptRefuseAChainNotFromTheFirstRoster() throws {
  var harness = try AuthorityHarness()
  let second = try harness.fleet.successor(of: harness.genesis) { _ in }
  let pending = try harness.device(harness.issue(), replyKey: PrekeyPrivateKey())
  #expect(harness.issuing(AuthorityFixture.grant(id: "mac-10"), chain: [second]).refusal == .chainNotHeld)
  #expect(harness.receiving(pending, chain: [second]).refusal == .chainNotHeld)
  #expect(harness.receiving(pending, chain: [harness.genesis, second]).refusal == nil)
}

/// A chain is whole when each roster names the one before by its content hash, as nodes require; a node may skip
/// versions, and so may the chain.
@Test(.timeLimit(.minutes(1))) func aChainMaySkipVersions() throws {
  var harness = try AuthorityHarness()
  let skipped = try harness.fleet.successor(of: harness.genesis) { $0.version += 1 }
  let (pending, _, _) = try harness.pending()
  let approval = try harness.approve(pending, chain: [harness.genesis, skipped])
  #expect(approval.roster.rosterVersion == 4)
}

/// The identity a token supersedes left the roster before the request came.
@Test(.timeLimit(.minutes(1))) func receivingRefusesAGrantWhoseSupersededIdentityIsGone() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(
    harness.issue(AuthorityFixture.grant(supersedes: Fleet.mac)), replyKey: PrekeyPrivateKey())
  let without = try harness.fleet.successor(of: harness.fleet.roster) { document in
    document.identities.removeAll { $0.id == Fleet.mac }
  }
  var refusal: EnrollmentAuthorityError?
  do {
    _ = try harness.authority.receive(pending.envelope.encoded, chain: [harness.genesis, without])
  } catch {
    refusal = error
  }
  #expect(refusal == .staleGrant)
}

/// The marks are read again from the head at approval: one the approved grant cannot hold, added since the token
/// was issued, refuses it as `stale_grant` and leaves the request pending. An approval narrowed to an ordinary node
/// holds them (issue #215).
@Test(.timeLimit(.minutes(1))) func approvalRefusesARelayMarkTheGrantCannotHoldAddedSinceTheToken() throws {
  var harness = try AuthorityHarness()
  let marked = try harness.fleet.relayRoster(after: harness.genesis, marks: [Fleet.mac: [.push]])
  let remarked = try harness.fleet.relayRoster(after: marked, marks: [Fleet.mac: [.route, .push]])
  var grant = AuthorityFixture.grant(supersedes: Fleet.mac)
  grant.vaultNode = true
  let pending = try harness.device(
    harness.issue(grant, chain: [harness.genesis, marked]), replyKey: PrekeyPrivateKey())
  _ = try harness.receiving(pending, chain: [harness.genesis, marked]).get()
  let changed = [harness.genesis, marked, remarked]
  #expect(harness.approving(pending, grant: grant, chain: changed).refusal == .staleGrant)
  var ordinary = grant
  ordinary.vaultNode = false
  let roster = try harness.approve(pending, grant: ordinary, chain: changed).roster
  #expect(roster.document.identities.first { $0.id == grant.id }?.relay == [.route, .push])
}

/// The next roster gets every check a node applies: here, a device key already in the roster.
@Test(.timeLimit(.minutes(1))) func approvalRefusesARosterNodesWouldRefuse() throws {
  var harness = try AuthorityHarness()
  let (pending, _, _) = try harness.pending(key: harness.fleet.key(Fleet.phone))
  let refusal = harness.approving(pending)
  #expect(refusal.refusal == .roster(.duplicateKey))
}

// MARK: - Ceiling

@Test(.timeLimit(.minutes(1))) func theCeilingAppliesToARemoteConfirmationOrASoftwareKey() throws {
  var harness = try AuthorityHarness()
  var vault = AuthorityFixture.grant()
  vault.vaultNode = true
  let cases: [(KeyProtection, EnrollmentConfirmation, Bool)] = [
    (AuthorityFixture.hardware, .localConsole, false), (AuthorityFixture.hardware, .remote, true),
    (KeyProtection(mldsa: .software, ecdsa: .hardware), .localConsole, true),
    (KeyProtection(mldsa: .hardware, ecdsa: .software), .localConsole, true),
  ]
  for (index, (protection, confirmation, applies)) in cases.enumerated() {
    var grant = vault
    grant.id = "mac-\(20 + index)"
    let (pending, waiting, _) = try harness.pending(grant, protection: protection, confirmation: confirmation)
    #expect(waiting.ceilingApplies == applies)
    if applies {
      let refusal = harness.approving(pending, grant: grant)
      #expect(refusal.refusal == .ceilingExceeded)
      var ordinary = grant
      ordinary.vaultNode = false
      _ = try harness.approve(pending, grant: ordinary)
    } else {
      _ = try harness.approve(pending, grant: grant)
    }
  }
}

/// A software presence key also brings the ceiling.
@Test(.timeLimit(.minutes(1))) func aSoftwarePresenceKeyBringsTheCeiling() throws {
  var harness = try AuthorityHarness()
  let pending = try harness.device(
    harness.issue(),
    presence: EnrollmentKey(
      signer: AuthorityFixture.devicePresenceKey.get(), protection: AuthorityFixture.software),
    replyKey: PrekeyPrivateKey())
  #expect(try harness.receive(pending).ceilingApplies)
}

@Test(.timeLimit(.minutes(1))) func theCeilingRefusesTiersAboveTheLowestCeremonyLevel() {
  func submitter(
    _ grantTiers: [String]?, binding bindingTiers: [String]?,
    tiers: [RosterTier] = [
      RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "release", ceremony: .touch),
    ]
  ) -> Bool {
    var roster = RosterDocument(
      fleetID: Fleet.fleetID, version: 1, previousHash: nil, epoch: 1,
      minimumEngineVersion: SemanticVersion.engine.description,
      minimumSuite: 1, tiers: tiers, roles: [], identities: [], vaultNodes: [], releaseKeys: [],
      recoveryKey: nil)
    roster.roles = [
      RosterRole(
        name: "submit", builtin: false,
        grants: [Grant(permission: "jobs.submit", scope: GrantScope(tiers: grantTiers), condition: .none)])
    ]
    let grant = EnrollmentGrant(
      kind: .operatorDevice, id: "laptop-2", owner: "operator", deviceClass: "mac",
      bindings: [RoleBinding(role: "submit", scope: bindingTiers.map { GrantScope(tiers: $0) }, expires: nil)]
    )
    return EnrollmentCeiling.isExceeded(by: grant, in: roster)
  }
  // The binding's own tier list is what is judged: it must be present, and name only current tiers at the lowest
  // level, literally.
  #expect(submitter(nil, binding: nil))
  #expect(submitter(["routine"], binding: nil))
  #expect(submitter(["release"], binding: nil))
  #expect(submitter(nil, binding: ["re*"]))
  #expect(submitter(nil, binding: ["rou*"]))
  #expect(submitter(["routine"], binding: ["routine", "release"]))
  #expect(submitter(["routine"], binding: ["routine", "staging"]))
  #expect(!submitter(nil, binding: ["routine"]))
  #expect(!submitter(["routine"], binding: ["routine"]))
  // The role's own tier lists may use patterns or name other tiers: the binding narrows them.
  #expect(!submitter(["r*"], binding: ["routine"]))
  #expect(!submitter(["routine", "release"], binding: ["routine"]))
  #expect(submitter(["r*"], binding: ["rou*"]))
  // Unrestricted tiers are refused even when every tier today is at the lowest level: a later roster may add one.
  let lowest = [RosterTier(name: "routine", ceremony: .auto)]
  #expect(submitter(nil, binding: nil, tiers: lowest))
  #expect(submitter(["routine"], binding: nil, tiers: lowest))
  #expect(submitter(nil, binding: nil, tiers: []))
  #expect(!submitter(nil, binding: ["routine"], tiers: lowest))
}

@Test(.timeLimit(.minutes(1))) func theCeilingRefusesAConsoleAndAVaultNode() {
  let roster = Fleet.roles
  let document = RosterDocument(
    fleetID: Fleet.fleetID, version: 1, previousHash: nil, epoch: 1,
    minimumEngineVersion: SemanticVersion.engine.description,
    minimumSuite: 1, tiers: [], roles: roster, identities: [], vaultNodes: [], releaseKeys: [],
    recoveryKey: nil)
  var grant = AuthorityFixture.grant()
  #expect(!EnrollmentCeiling.isExceeded(by: grant, in: document))
  grant.vaultNode = true
  #expect(EnrollmentCeiling.isExceeded(by: grant, in: document))
  let console = EnrollmentGrant(kind: .console, id: "console-2", owner: "operator", deviceClass: "mac")
  #expect(EnrollmentCeiling.isExceeded(by: console, in: document))
}

/// A role holding a permission whose floor needs more than no condition, such as `schedule.tuning.write`, which
/// needs the device, is above the ceiling.
@Test(.timeLimit(.minutes(1))) func theCeilingRefusesARoleAboveTheLowestFloor() {
  let reader = RosterRole(
    name: "reader", builtin: false,
    grants: [Grant(permission: "policy.read", scope: GrantScope(), condition: .none)])
  let document = RosterDocument(
    fleetID: Fleet.fleetID, version: 1, previousHash: nil, epoch: 1,
    minimumEngineVersion: SemanticVersion.engine.description,
    minimumSuite: 1, tiers: [], roles: Fleet.roles + [reader], identities: [], vaultNodes: [],
    releaseKeys: [],
    recoveryKey: nil)
  func laptop(_ role: String) -> EnrollmentGrant {
    EnrollmentGrant(
      kind: .operatorDevice, id: "laptop-2", owner: "operator", deviceClass: "mac",
      bindings: [RoleBinding(role: role, scope: nil, expires: nil)])
  }
  #expect(EnrollmentCeiling.isExceeded(by: laptop("scheduler"), in: document))
  #expect(!EnrollmentCeiling.isExceeded(by: laptop("reader"), in: document))
}

/// Which permissions the tier rule covers comes from their floors: a floor set by tier, and only when its lowest
/// level needs no condition; a permission whose floor does not depend on the tier is judged by that floor alone.
@Test(.timeLimit(.minutes(1))) func theCeilingReadsTierRulesFromTheFloors() {
  let document = RosterDocument(
    fleetID: Fleet.fleetID, version: 1, previousHash: nil, epoch: 1,
    minimumEngineVersion: SemanticVersion.engine.description,
    minimumSuite: 1, tiers: [RosterTier(name: "routine", ceremony: .auto)],
    roles: [
      RosterRole(
        name: "holder", builtin: false,
        grants: [Grant(permission: "held", scope: GrantScope(tiers: ["routine"]), condition: .none)]),
      RosterRole(
        name: "anywhere", builtin: false,
        grants: [Grant(permission: "held", scope: GrantScope(), condition: .none)]
      ),
    ],
    identities: [], vaultNodes: [], releaseKeys: [], recoveryKey: nil)
  func exceeded(_ role: String, _ floor: PermissionFloor, binding tiers: [String]? = ["routine"]) -> Bool {
    let grant = EnrollmentGrant(
      kind: .operatorDevice, id: "laptop-2", owner: "operator", deviceClass: "mac",
      bindings: [RoleBinding(role: role, scope: tiers.map { GrantScope(tiers: $0) }, expires: nil)])
    return EnrollmentCeiling.isExceeded(by: grant, in: document, floors: ["held": floor])
  }
  func tiered(auto: FloorRequirement) -> PermissionFloor {
    .byTier(TierFloor(auto: auto, touch: .condition(.device), template: .template, deploy: .template))
  }
  #expect(!exceeded("anywhere", tiered(auto: .condition(.none))))
  #expect(exceeded("holder", tiered(auto: .condition(.none)), binding: nil))
  #expect(exceeded("anywhere", tiered(auto: .condition(.device))))
  #expect(exceeded("anywhere", tiered(auto: .template)))
  #expect(!exceeded("anywhere", .condition(.none), binding: nil))
  #expect(exceeded("anywhere", .condition(.device), binding: nil))
}

// MARK: - Narrowing

@Test(.timeLimit(.minutes(1))) func narrowingRules() {
  let token = EnrollmentGrant(
    kind: .node, id: "mac-9", owner: "operator", deviceClass: "mac", labels: ["macos", "gpu"],
    bindings: [
      RoleBinding(role: "worker", scope: GrantScope(jobClasses: ["build", "test"]), expires: 2000),
      RoleBinding(role: "scheduler", scope: nil, expires: nil),
    ],
    capacityCaps: CapacityCaps(memoryBytes: 100, cpuMillis: 10), expires: 5000, vaultNode: true,
    supersedes: "mac-1")
  func with(_ change: (inout EnrollmentGrant) -> Void) -> EnrollmentGrant {
    var grant = token
    change(&grant)
    return grant
  }
  let admitted = [
    token, with { $0.labels = [] }, with { $0.bindings = [] }, with { $0.bindings.removeFirst() },
    with { $0.bindings[0].scope = GrantScope(jobClasses: ["build"]) }, with { $0.bindings[0].expires = 1999 },
    with { $0.bindings[1].scope = GrantScope(jobClasses: ["build*"]) },
    with { $0.bindings[1].expires = 10 }, with { $0.bindings[1].scope = GrantScope(own: true) },
    with { $0.capacityCaps = CapacityCaps(memoryBytes: 99, cpuMillis: 10, gpus: 0) },
    with { $0.expires = 4999 }, with { $0.vaultNode = false },
  ]
  for grant in admitted { #expect(token.admits(grant)) }
  let refused = [
    with { $0.kind = .agent }, with { $0.id = "mac-10" }, with { $0.owner = "other" },
    with { $0.deviceClass = "linux" }, with { $0.supersedes = nil }, with { $0.supersedes = "mac-2" },
    with { $0.labels.append("linux") },
    with { $0.bindings.append(RoleBinding(role: "operator-submit", scope: nil, expires: nil)) },
    with { $0.bindings[0].role = "agent" }, with { $0.bindings[0].scope = nil },
    with { $0.bindings[0].scope = GrantScope(jobClasses: ["build", "deploy"]) },
    with { $0.bindings[0].scope = GrantScope(jobClasses: ["b*"]) },
    with { $0.bindings[0].scope = GrantScope(jobClasses: ["build"], own: false) },
    // A restricted dimension dropped, though another is added.
    with { $0.bindings[0].scope = GrantScope(own: true) },
    // An unscoped binding given `own: false`, which means nothing.
    with { $0.bindings[1].scope = GrantScope(own: false) },
    with { $0.bindings[0].expires = nil }, with { $0.bindings[0].expires = 2001 },
    with { $0.capacityCaps = CapacityCaps(memoryBytes: 101, cpuMillis: 10) },
    with { $0.capacityCaps = CapacityCaps(memoryBytes: nil, cpuMillis: 10) }, with { $0.capacityCaps = nil },
    with { $0.expires = nil }, with { $0.expires = 5001 },
  ]
  for grant in refused { #expect(!token.admits(grant)) }

  var ordinary = token
  ordinary.vaultNode = false
  #expect(!ordinary.admits(with { $0.vaultNode = true }))
  var patterned = token
  patterned.bindings[0].scope = GrantScope(repos: ["github.com/acme/*"])
  #expect(patterned.admits(patterned))
  #expect(!patterned.admits(with { $0.bindings[0].scope = GrantScope(repos: ["github.com/acme/tools"]) }))
}

// MARK: - The authority's own setup

@Test(.timeLimit(.minutes(1))) func theSignerMustFitTheFleetTrust() throws {
  let production = try Fleet(trust: .production)
  let development = try Fleet(trust: .development)
  let other = try AuthorityFixture.otherKey.get()
  let refused: [(FleetTrust, EnrollmentSigner)] = [
    (development.fleetTrust, .development(other)),
    (development.fleetTrust, AuthorityHarness.signer(production)),
    (production.fleetTrust, .development(production.developmentKey)),
    (
      FleetTrust(fleetID: Fleet.fleetID, rosters: .production(genesisAnchor: nil)),
      AuthorityHarness.signer(production)
    ),
  ]
  for (trust, signer) in refused {
    #expect(throws: EnrollmentAuthorityError.signerNotAuthority) {
      try EnrollmentAuthority(trust: trust, signer: signer, clock: production.clock)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func thePrekeyLifetimeIsBounded() throws {
  var harness = try AuthorityHarness()
  for lifetime in [0, AuthorityPrekey.maximumLifetime + 1] {
    let refusal = try harness.publishing(lifetime: lifetime)
    #expect(refusal.refusal == .invalidLifetime)
  }
}

/// A clock that moves a second each time it is read.
private final class TickingClock: VerifyingClock, SigningClock {
  let base: ManualClock

  init(_ base: ManualClock) { self.base = base }

  func now() -> Date {
    base.advance(by: 1)
    return base.now()
  }
}

/// A token's announcement is issued at the second its lifetime is counted from, so the slot it opens closes at the
/// token's expiry however the clock moves while it is signed.
@Test(.timeLimit(.minutes(1))) func anAnnouncementExpiresWithItsToken() throws {
  let harness = try AuthorityHarness()
  let authority = try EnrollmentAuthority(
    trust: harness.fleet.fleetTrust, signer: AuthorityHarness.signer(harness.fleet),
    clock: TickingClock(harness.fleet.clock))
  let bundle = try authority.issue(
    AuthorityFixture.grant(), addressHint: "127.0.0.1:7600", chain: [harness.genesis])
  let tokenExpiry = try #require(authority.ledger.tokens.first?.expiresAt)
  let announced = try authority.announce(bundle.token.id, current: harness.genesis)
  #expect(try SignedObject(parsing: announced).header.expiresAt == tokenExpiry)
}

@Test(.timeLimit(.minutes(1))) func theAuthorityIsRedacted() throws {
  var harness = try AuthorityHarness()
  _ = try harness.pending()
  #expect("\(harness.authority)" == "EnrollmentAuthority(redacted)")
  #expect(String(reflecting: harness.authority) == "EnrollmentAuthority(redacted)")
  var dump = ""
  Swift.dump(harness.authority, to: &dump)
  #expect(!dump.contains("hash") && !dump.contains("prekey"))
}

@Test(.timeLimit(.minutes(1))) func authorityErrorReasonsAreStable() {
  let reasons: [(EnrollmentAuthorityError, String)] = [
    (.signerNotAuthority, "signer_not_authority"), (.invalidLifetime, "invalid_lifetime"),
    (.invalidGrant, "invalid_grant"), (.reservedName, "reserved_name"),
    (.bundle(.invalidBundle), "invalid_bundle"),
    (.noOpenToken, "no_open_token"), (.tokenUsed, "token_used"), (.tokenExpired, "token_expired"),
    (.duplicateRequest, "duplicate_request"), (.request(.invalidProof), "invalid_proof"),
    (.unknownRequest, "unknown_request"), (.requestNotPending, "request_not_pending"),
    (.requestExpired, "request_expired"), (.fingerprintMismatch, "fingerprint_mismatch"),
    (.fingerprintAttemptsExhausted, "fingerprint_attempts_exhausted"),
    (.wideningRefused, "widening_refused"), (.ceilingExceeded, "ceiling_exceeded"),
    (.staleGrant, "stale_grant"), (.idReused, "id_reused"), (.chainNotHeld, "chain_not_held"),
    (.roster(.duplicateKey), "duplicate_key"),
    (.signingFailed, "signing_failed"), (.sealingFailed, "sealing_failed"),
    (.responseTooLarge, "response_too_large"), (.invalidMaximumRefusals, "invalid_maximum_refusals"),
  ]
  for (error, reason) in reasons { #expect(error.reason == reason) }
}

extension Result {
  /// The failure, or nil on success.
  var refusal: Failure? {
    guard case .failure(let error) = self else { return nil }
    return error
  }
}

/// What is pending, as `receive` answered it, for a later run to approve or deny: never what was answered, nor a
/// request whose token was swept. What was answered is still held, so a later run does not take it in again.
@Test(.timeLimit(.minutes(1))) func theAuthorityListsTheRequestsPending() throws {
  var harness = try AuthorityHarness()
  let (first, shown, _) = try harness.pending()
  let (second, _, _) = try harness.pending(
    AuthorityFixture.grant(id: "mac-10"), key: AuthorityFixture.otherKey.get())
  #expect(
    harness.authority.holds(first.requestID) && !harness.authority.holds(SignedObjectHeader.newUniqueID()))
  let listed = harness.authority.pendingApprovals
  #expect(listed.map(\.requestID) == [first.requestID, second.requestID])
  #expect(listed.first?.grant == shown.grant)
  #expect(listed.first?.claim == shown.claim)
  #expect(listed.first?.fingerprint == shown.fingerprint)
  #expect(listed.first?.ceilingApplies == shown.ceilingApplies)
  _ = try harness.approve(first)
  #expect(harness.authority.pendingApprovals.map(\.requestID) == [second.requestID])
  try harness.authority.deny(second.requestID)
  #expect(harness.authority.pendingApprovals.isEmpty)
  #expect(harness.authority.holds(first.requestID) && harness.authority.holds(second.requestID))
  let (late, _, _) = try harness.pending(
    AuthorityFixture.grant(id: "mac-11"), key: AuthorityFixture.otherKey.get())
  #expect(harness.authority.pendingApprovals.map(\.requestID) == [late.requestID])
  harness.fleet.clock.advance(by: TimeInterval(EnrollmentToken.lifetime + 1))
  _ = harness.authority.sweep()
  #expect(harness.authority.pendingApprovals.isEmpty)
}

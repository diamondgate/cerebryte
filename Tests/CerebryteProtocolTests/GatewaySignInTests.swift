import CerebryteProtocol
import Foundation
import Testing

/// `document` with the built-in `model-gateway` role and gateway-1, a node bound to it, whose binding expires at
/// `bindingExpires` when given.
func withGateway(
  _ document: RosterDocument, key: SoftwareCompositeSigningKey, bindingExpires: Int64? = nil
) -> RosterDocument {
  var roster = document
  roster.roles.append(
    RosterRole(
      name: "model-gateway", builtin: true,
      grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
        Grant(permission: $0, scope: GrantScope(), condition: .none)
      }))
  var gateway = roster.identities[2]
  gateway.id = "gateway-1"
  gateway.identityKey.publicKey = key.publicKey.rawRepresentation
  gateway.bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: bindingExpires)]
  roster.identities.append(gateway)
  return roster
}

/// gateway-1 of the shared fleet signing in, and a verifier that keeps its replay store.
private struct SignIns {
  let fleet: RosterFixture
  let gatewayKey: SoftwareCompositeSigningKey
  let current: VerifiedRoster
  let store = InMemoryReplayStore()
  let verifier: GatewaySignInVerifier

  /// - Parameters:
  ///   - alsoServingUntil: when given, gateway-1 is also bound, until then, to a role of its own that grants
  ///     `node.model.serve`.
  ///   - signerExpires: when given, gateway-1 itself expires then.
  ///   - alsoBoundNotServing: gateway-1 is also bound, with no expiry, to a role that does not grant
  ///     `node.model.serve`.
  init(
    development: Bool = false, bindingExpires: Int64? = nil, alsoServingUntil: Int64? = nil,
    signerExpires: Int64? = nil, alsoBoundNotServing: Bool = false
  ) throws {
    fleet = try RosterFixture()
    gatewayKey = try SoftwareCompositeSigningKey()
    var document = withGateway(try fleet.genesis(), key: gatewayKey, bindingExpires: bindingExpires)
    let gateway = document.identities.count - 1
    document.identities[gateway].expires = signerExpires
    if alsoBoundNotServing {
      document.roles.append(
        RosterRole(
          name: "not-serving", builtin: false,
          grants: [Grant(permission: "node.heartbeat", scope: GrantScope(), condition: .none)]))
      document.identities[gateway].bindings.append(RoleBinding(role: "not-serving", scope: nil, expires: nil))
    }
    if let alsoServingUntil {
      document.roles.append(
        RosterRole(
          name: "serving", builtin: false,
          grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
      document.identities[document.identities.count - 1].bindings.append(
        RoleBinding(role: "serving", scope: nil, expires: alsoServingUntil))
    }
    current =
      development
      ? try fleet.developmentVerifier().verify(
        try fleet.signedByDevelopmentKey(document), current: nil, highestEpochSeen: 0)
      : try fleet.productionVerifier().verify(
        try fleet.signedByVaultAndConsole(document, rosterVersion: 0), current: nil, highestEpochSeen: 0)
    verifier = GatewaySignInVerifier(clock: fleet.clock, replayStore: store)
  }

  /// A sign-in by the roster identity `signer`, with `key`, or gateway-1's when nil.
  func signIn(
    by signer: String = "gateway-1", key: SoftwareCompositeSigningKey? = nil,
    body: String = #"{"service":"model"}"#, issuedAt: Int64 = Fixture.now, lifetime: Int64 = 120
  ) throws -> Data {
    try signIn(
      as: .rosterKey(signer), key: key ?? gatewayKey, body: body, issuedAt: issuedAt, lifetime: lifetime)
  }

  func signIn(
    as reference: SignerReference, key: SoftwareCompositeSigningKey, body: String = #"{"service":"model"}"#,
    issuedAt: Int64 = Fixture.now, lifetime: Int64 = 120
  ) throws -> Data {
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .gatewaySignIn,
      fleetID: Fixture.fleet, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt,
      expiresAt: issuedAt + lifetime, epoch: 1, rosterVersion: 1, signer: reference,
      audience: GatewaySignIn.audience)
    return try SignedObject.sign(header: header, body: Data(body.utf8), signers: [.identity(reference, key)])
      .encoded
  }

  func check(_ encoded: Data) throws(GatewaySignInRejection) -> CheckedGatewaySignIn {
    try verifier.check(encoded, current: current, highestEpochSeen: 1)
  }

  /// gateway-1's sign-in, checked and committed: what a listener holds the link under.
  func held() throws -> VerifiedGatewaySignIn { try verifier.commit(try check(try signIn())) }

  /// The roster after the current one, with `change` made to it and gateway-1 at `gateway`, as a listener adopts it.
  func next(_ change: (inout RosterDocument, _ gateway: Int) -> Void) throws -> VerifiedRoster {
    var document = try fleet.update(of: current)
    change(&document, try #require(document.identities.firstIndex { $0.id == "gateway-1" }))
    return try fleet.productionVerifier().verify(
      try fleet.signedByVaultAndConsole(document, rosterVersion: current.document.version), current: current,
      highestEpochSeen: current.document.epoch)
  }

  func rejection(_ encoded: Data) -> GatewaySignInRejection? {
    do {
      _ = try check(encoded)
      return nil
    } catch {
      return error
    }
  }
}

@Suite(.timeLimit(.minutes(1)))
struct GatewaySignInTests {
  /// No sign-in is larger than ``GatewaySignIn/maximumCount``: one naming the longest signer id, with the largest
  /// body and a presence signature beside its identity one, which its checks then refuse as `signers_not_authorized`,
  /// comes within the few bytes by which each signature's DER encoding of ECDSA may be shorter.
  @Test(.timeLimit(.minutes(1))) func theLargestSignInIsTheMaximumCount() throws {
    let signer = SignerReference.rosterKey(String(repeating: "g", count: 255))
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .gatewaySignIn,
      fleetID: Fixture.fleet, uniqueID: UUID(), issuedAt: Fixture.now, expiresAt: Fixture.now + 120,
      epoch: .max, rosterVersion: .max, signer: signer, presenceSigner: signer,
      audience: GatewaySignIn.audience)
    let object = try SignedObject.sign(
      header: header, body: Data(repeating: 0x20, count: GatewaySignIn.maximumBodySize),
      signers: [
        .identity(signer, try SoftwareCompositeSigningKey()),
        .presence(signer, try SoftwareCompositeSigningKey()),
      ])
    let count = object.encoded.count
    #expect(count <= GatewaySignIn.maximumCount)
    #expect(GatewaySignIn.maximumCount - count <= 16)
  }

  @Test(.timeLimit(.minutes(1))) func aServingNodesSignInNamesItsSignerEpochAndUniqueID() throws {
    let signIns = try SignIns()
    let encoded = try signIns.signIn()
    let verified = try signIns.verifier.commit(try signIns.check(encoded))
    let header = try SignedObject(parsing: encoded).header
    #expect(verified.signer == "gateway-1")
    #expect(verified.epoch == 1)
    #expect(verified.uniqueID == header.uniqueID)
    #expect(verified.servesUntil == nil)
    #expect(!verified.acceptedUnderDevelopmentKey)
  }

  /// The latest of the serving bindings live at the check, and nil once one of them never expires.
  @Test(.timeLimit(.minutes(1))) func aSignInSaysUntilWhenItsSignerServes() throws {
    for (bindingExpires, alsoServingUntil, expected) in [
      (Fixture.now + 10, nil, Fixture.now + 10), (Fixture.now + 10, Fixture.now + 20, Fixture.now + 20),
      (Fixture.now - 1, Fixture.now + 20, Fixture.now + 20),
    ] as [(Int64?, Int64?, Int64?)] {
      let signIns = try SignIns(bindingExpires: bindingExpires, alsoServingUntil: alsoServingUntil)
      #expect(try signIns.verifier.commit(try signIns.check(try signIns.signIn())).servesUntil == expected)
    }
    let unbounded = try SignIns(alsoServingUntil: Fixture.now + 20)
    #expect(try unbounded.verifier.commit(try unbounded.check(try unbounded.signIn())).servesUntil == nil)
  }

  /// A signer past its own expiry holds no permission, so it serves until the earlier of its expiry and its serving
  /// bindings', and without a limit only when neither expires.
  @Test(.timeLimit(.minutes(1))) func aSignInServesNoLongerThanItsSigner() throws {
    for (bindingExpires, signerExpires, expected) in [
      (Fixture.now + 20, Fixture.now + 10, Fixture.now + 10),
      (Fixture.now + 10, Fixture.now + 20, Fixture.now + 10),
      (nil, Fixture.now + 10, Fixture.now + 10), (nil, nil, nil),
    ] as [(Int64?, Int64?, Int64?)] {
      let signIns = try SignIns(bindingExpires: bindingExpires, signerExpires: signerExpires)
      #expect(
        try signIns.verifier.commit(try signIns.check(try signIns.signIn())).servesUntil == expected,
        "binding \(String(describing: bindingExpires)), signer \(String(describing: signerExpires))")
    }
  }

  /// Only a binding to a role that grants `node.model.serve` counts: one with no expiry to another role does not
  /// lift the serving binding's limit.
  @Test(.timeLimit(.minutes(1))) func aSignInServesUntilItsServingBindingsOnly() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 10, alsoBoundNotServing: true)
    #expect(
      try signIns.verifier.commit(try signIns.check(try signIns.signIn())).servesUntil == Fixture.now + 10)
  }

  /// A signer that expires between check and commit is refused for its own expiry, not its binding's.
  @Test(.timeLimit(.minutes(1))) func aSignInWhoseSignerExpiresBeforeItsCommitIsRefused() throws {
    let signIns = try SignIns(signerExpires: Fixture.now + 10)
    let checked = try signIns.check(try signIns.signIn())
    signIns.fleet.clock.set(TimeInterval(Fixture.now + 11))
    #expect(throws: GatewaySignInRejection.object(.signerExpired)) { try signIns.verifier.commit(checked) }
  }

  /// Time passes between check and commit: a sign-in whose serving binding expired meanwhile records nothing, so
  /// another copy checked while the binding is live passes.
  @Test(.timeLimit(.minutes(1))) func aSignInWhoseBindingExpiresBeforeItsCommitIsRefused() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 10)
    let encoded = try signIns.signIn()
    let late = try signIns.check(encoded)
    let onTime = try signIns.check(encoded)
    signIns.fleet.clock.set(TimeInterval(Fixture.now + 11))
    #expect(throws: GatewaySignInRejection.permissionDenied(.bindingExpired)) {
      try signIns.verifier.commit(late)
    }
    signIns.fleet.clock.set(TimeInterval(Fixture.now + 10))
    #expect(try signIns.verifier.commit(onTime).servesUntil == Fixture.now + 10)
  }

  /// A roster never resolves the development key, development trust included: only a gateway's own key signs in.
  @Test(.timeLimit(.minutes(1))) func theDevelopmentKeyNeverSignsIn() throws {
    let signIns = try SignIns(development: true)
    #expect(
      signIns.rejection(try signIns.signIn(as: .developmentKey, key: signIns.fleet.developmentKey))
        == .object(.developmentSignerNotAccepted))
  }

  @Test(.timeLimit(.minutes(1))) func aCheckRecordsNothingAndACommitRecordsTheSignIn() throws {
    let signIns = try SignIns()
    let encoded = try signIns.signIn()
    let first = try signIns.check(encoded)
    let second = try signIns.check(encoded)
    _ = try signIns.verifier.commit(first)
    #expect(signIns.rejection(encoded) == .object(.replayed))
    #expect(throws: GatewaySignInRejection.object(.replayed)) { try signIns.verifier.commit(second) }
  }

  /// Replay is kept per sign-in, not per gateway: a gateway signs in anew whenever it dials again.
  @Test(.timeLimit(.minutes(1))) func anotherSignInOfTheSameGatewayPassesAfterTheFirst() throws {
    let signIns = try SignIns()
    _ = try signIns.verifier.commit(try signIns.check(try signIns.signIn()))
    #expect(try signIns.verifier.commit(try signIns.check(try signIns.signIn())).signer == "gateway-1")
  }

  @Test(.timeLimit(.minutes(1))) func aSignInIsCommittedOnlyByTheVerifierThatCheckedIt() throws {
    let signIns = try SignIns()
    let checked = try signIns.check(try signIns.signIn())
    let other = GatewaySignInVerifier(clock: signIns.fleet.clock, replayStore: signIns.store)
    #expect(throws: GatewaySignInRejection.object(.checkedByAnotherVerifier)) { try other.commit(checked) }
  }

  @Test(.timeLimit(.minutes(1))) func aSignInThatExpiresBeforeItsCommitIsRefused() throws {
    let signIns = try SignIns()
    let checked = try signIns.check(try signIns.signIn())
    signIns.fleet.clock.set(TimeInterval(Fixture.now + 120 + SignedObjectVerifier.clockTolerance + 1))
    #expect(throws: GatewaySignInRejection.object(.expired)) { try signIns.verifier.commit(checked) }
  }

  @Test(.timeLimit(.minutes(1))) func aSignInUnderADevelopmentRosterIsMarked() throws {
    let signIns = try SignIns(development: true)
    #expect(try signIns.verifier.commit(try signIns.check(try signIns.signIn())).acceptedUnderDevelopmentKey)
  }

  /// The permission is judged on the clock at receipt, as the signer's standing is.
  @Test(.timeLimit(.minutes(1))) func theServingPermissionIsJudgedNow() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 10)
    let encoded = try signIns.signIn()
    _ = try signIns.check(encoded)
    signIns.fleet.clock.set(TimeInterval(Fixture.now + 11))
    #expect(signIns.rejection(encoded) == .permissionDenied(.bindingExpired))
  }

  /// No vault node signs in, whatever its roles: a roster that grants one `node.model.serve` is refused at load
  /// under either trust, and one that does not is refused here before its permission is looked at.
  @Test(.timeLimit(.minutes(1))) func aVaultNodeNeverSignsIn() throws {
    let signIns = try SignIns()
    #expect(
      signIns.rejection(try signIns.signIn(by: "vault-1", key: signIns.fleet.vaultNode)) == .vaultNodeServes)
    var serving = withGateway(try signIns.fleet.genesis(), key: signIns.gatewayKey)
    serving.identities[0].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    #expect(throws: RosterRejection.vaultNodeServes) {
      try signIns.fleet.productionVerifier().verify(
        try signIns.fleet.signedByVaultAndConsole(serving, rosterVersion: 0), current: nil,
        highestEpochSeen: 0)
    }
    #expect(throws: RosterRejection.vaultNodeServes) {
      try signIns.fleet.developmentVerifier().verify(
        try signIns.fleet.signedByDevelopmentKey(serving), current: nil, highestEpochSeen: 0)
    }
  }

  /// A roster that changes nothing about gateway-1 leaves it serving until the same second, and the held sign-in
  /// unchanged.
  @Test(.timeLimit(.minutes(1))) func aHeldLinkServesOnUnderAnUnchangedRoster() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 600)
    let held = try signIns.held()
    let next = try signIns.next { _, _ in }
    #expect(try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now) == held)
    #expect(try GatewaySignInVerifier.recheck(held, against: signIns.current, at: Fixture.now) == held)
  }

  /// The roster moves the serving time either way, and only the serving time.
  @Test(.timeLimit(.minutes(1))) func aHeldLinkServesUntilWhatItsLatestRosterSays() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 600)
    let held = try signIns.held()
    for (bindingExpires, signerExpires, expected) in [
      (Fixture.now + 100, nil, Fixture.now + 100), (Fixture.now + 900, nil, Fixture.now + 900),
      (nil, nil, nil), (Fixture.now + 900, Fixture.now + 300, Fixture.now + 300),
    ] as [(Int64?, Int64?, Int64?)] {
      let next = try signIns.next { document, gateway in
        document.identities[gateway].bindings[0].expires = bindingExpires
        document.identities[gateway].expires = signerExpires
      }
      let rechecked = try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now)
      #expect(rechecked.servesUntil == expected, "\(String(describing: bindingExpires))")
      #expect(rechecked.signer == held.signer)
      #expect(rechecked.epoch == held.epoch)
      #expect(rechecked.uniqueID == held.uniqueID)
      #expect(rechecked.acceptedUnderDevelopmentKey == held.acceptedUnderDevelopmentKey)
    }
  }

  @Test(.timeLimit(.minutes(1))) func aHeldLinkWhoseSignerLostThePermissionServesNoMore() throws {
    let signIns = try SignIns()
    let held = try signIns.held()
    let next = try signIns.next { document, gateway in document.identities[gateway].bindings = [] }
    #expect(throws: GatewaySignInRejection.permissionDenied(.permissionNotGranted)) {
      try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now)
    }
  }

  @Test(.timeLimit(.minutes(1))) func aHeldLinkWhoseSignerIsSuspendedRevokedOrRemovedServesNoMore() throws {
    let signIns = try SignIns()
    let held = try signIns.held()
    for (status, expected) in [
      (IdentityStatus.suspended, SignedObjectRejection.signerNotActive), (.revoked, .signerNotActive),
    ] {
      let next = try signIns.next { document, gateway in document.identities[gateway].status = status }
      #expect(throws: GatewaySignInRejection.object(expected), "\(status)") {
        try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now)
      }
    }
    let removed = try signIns.next { document, gateway in document.identities.remove(at: gateway) }
    #expect(throws: GatewaySignInRejection.object(.unknownSigner)) {
      try GatewaySignInVerifier.recheck(held, against: removed, at: Fixture.now)
    }
  }

  /// A roster cannot name a node that holds `node.model.serve` in `vault_nodes`, so one that names gateway-1 there
  /// takes its binding too; it is refused for being a vault node, the check before the permission.
  @Test(.timeLimit(.minutes(1))) func aHeldLinkWhoseSignerBecameAVaultNodeServesNoMore() throws {
    let signIns = try SignIns()
    let held = try signIns.held()
    let next = try signIns.next { document, gateway in
      document.identities[gateway].bindings = []
      document.vaultNodes.append("gateway-1")
    }
    #expect(throws: GatewaySignInRejection.vaultNodeServes) {
      try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now)
    }
  }

  /// Past its serving time the signer serves no more, under the roster it signed in under too: its serving
  /// binding has expired, or it itself has.
  @Test(.timeLimit(.minutes(1))) func aHeldLinkServesNoLongerThanItsServingTime() throws {
    let binding = try SignIns(bindingExpires: Fixture.now + 600)
    let bound = try binding.held()
    #expect(
      try GatewaySignInVerifier.recheck(bound, against: binding.current, at: Fixture.now + 600) == bound)
    #expect(throws: GatewaySignInRejection.permissionDenied(.bindingExpired)) {
      try GatewaySignInVerifier.recheck(bound, against: binding.current, at: Fixture.now + 601)
    }
    let signer = try SignIns(bindingExpires: Fixture.now + 600, signerExpires: Fixture.now + 300)
    let expiring = try signer.held()
    #expect(expiring.servesUntil == Fixture.now + 300)
    #expect(
      try GatewaySignInVerifier.recheck(expiring, against: signer.current, at: Fixture.now + 300) == expiring)
    #expect(throws: GatewaySignInRejection.object(.signerExpired)) {
      try GatewaySignInVerifier.recheck(expiring, against: signer.current, at: Fixture.now + 301)
    }
  }

  /// A new epoch alone ends nothing: the held sign-in keeps the epoch it was signed under.
  @Test(.timeLimit(.minutes(1))) func aNewEpochAloneLeavesAHeldLinkServing() throws {
    let signIns = try SignIns(bindingExpires: Fixture.now + 600)
    let held = try signIns.held()
    let next = try signIns.next { document, _ in document.epoch += 1 }
    #expect(next.document.epoch == held.epoch + 1)
    #expect(try GatewaySignInVerifier.recheck(held, against: next, at: Fixture.now) == held)
  }
}

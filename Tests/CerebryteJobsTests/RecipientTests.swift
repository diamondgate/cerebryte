import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

/// Every node of the test fleet, sorted by bytes as a box lists them.
private let allNodes = [Fleet.linux, Fleet.mac, Fleet.otherMac, Fleet.vault]

@Test(.timeLimit(.minutes(1))) func everyNodeWhoseGrantCoversTheJobIsARecipient() throws {
  let fleet = try Fleet()
  let prekeys = try fleet.verifiedPrekeys(for: allNodes, under: fleet.roster)
  let selection = RecipientSelection(
    for: try schedule(), in: fleet.roster, prekeys: prekeys, at: fleet.clock.unixSeconds)
  #expect(selection.prekeys.map(\.node) == allNodes)
  #expect(selection.withoutPrekey.isEmpty)
  #expect(selection.recipients.map(\.id) == allNodes)
}

@Test(.timeLimit(.minutes(1))) func everyLabelTheJobAsksForMustBeTheNodes() throws {
  let fleet = try Fleet()
  let prekeys = try fleet.verifiedPrekeys(for: allNodes, under: fleet.roster)
  let now = fleet.clock.unixSeconds
  #expect(
    RecipientSelection(for: try schedule(labels: ["macos"]), in: fleet.roster, prekeys: prekeys, at: now)
      .prekeys.map(\.node) == [Fleet.mac, Fleet.otherMac])
  #expect(
    RecipientSelection(
      for: try schedule(labels: ["macos", "linux"]), in: fleet.roster, prekeys: prekeys, at: now
    ).prekeys.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func suspendedExpiredAndUngrantedNodesAreLeftOut() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let roster = try fleet.successor(of: fleet.roster) { document in
    document.roles.append(
      RosterRole(
        name: "test-runner", builtin: false,
        grants: [
          Grant(permission: "node.jobs.run", scope: GrantScope(jobClasses: ["test*"]), condition: .none)
        ]))
    for index in document.identities.indices {
      switch document.identities[index].id {
      case Fleet.mac: document.identities[index].status = .suspended
      case Fleet.otherMac: document.identities[index].expires = now - 1
      case Fleet.linux:
        document.identities[index].bindings = [RoleBinding(role: "test-runner", scope: nil, expires: nil)]
      default: break
      }
    }
  }
  let prekeys = try fleet.verifiedPrekeys(for: [Fleet.vault, Fleet.linux], under: roster)
  let selection = RecipientSelection(for: try schedule(), in: roster, prekeys: prekeys, at: now)
  #expect(selection.prekeys.map(\.node) == [Fleet.vault])
  #expect(selection.withoutPrekey.isEmpty)
  // The narrower grant covers its own class.
  #expect(
    RecipientSelection(for: try schedule(jobClass: "test-unit"), in: roster, prekeys: prekeys, at: now)
      .prekeys.map(\.node) == [Fleet.linux, Fleet.vault])
}

@Test(.timeLimit(.minutes(1))) func aCoveredNodeWithoutAValidPrekeyIsLeftOutAndReported() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let prekeys = try fleet.verifiedPrekeys(for: [Fleet.mac], under: fleet.roster)
  let selection = RecipientSelection(for: try schedule(), in: fleet.roster, prekeys: prekeys, at: now)
  #expect(selection.prekeys.map(\.node) == [Fleet.mac])
  #expect(selection.withoutPrekey == [Fleet.linux, Fleet.otherMac, Fleet.vault])
}

/// With nobody left, there is nothing to seal to, and never a cleartext fallback.
@Test(.timeLimit(.minutes(1))) func withNoRecipientLeftNothingIsSealed() throws {
  let fleet = try Fleet()
  let selection = RecipientSelection(
    for: try schedule(), in: fleet.roster, prekeys: [], at: fleet.clock.unixSeconds)
  #expect(selection.prekeys.isEmpty)
  #expect(selection.withoutPrekey == allNodes)
  #expect(throws: SealingError.noRecipients) {
    try SealedBox.seal(Data("payload".utf8), to: selection.recipients, binding: binding(fleet))
  }
}

/// A prekey counts only while it can be sealed to: within its validity at the selection's time, give or take the
/// clock tolerance, and checked against the very roster selected from.
@Test(.timeLimit(.minutes(1))) func onlyAPrekeyValidNowAndCheckedAgainstThisRosterCounts() throws {
  let fleet = try Fleet()
  let start = fleet.clock.unixSeconds
  let prekeys = try fleet.verifiedPrekeys(for: [Fleet.mac], under: fleet.roster, lifetime: 3600)
  let expiresAt = start + 3600
  for (now, counted) in [
    (start - 120, true), (start - 121, false), (expiresAt + 120, true), (expiresAt + 121, false),
  ] {
    let selection = RecipientSelection(
      for: try schedule(labels: ["macos"]), in: fleet.roster, prekeys: prekeys, at: now)
    #expect(selection.prekeys.map(\.node) == (counted ? [Fleet.mac] : []), "at \(now - start)")
  }
  let next = try fleet.successor(of: fleet.roster) { _ in }
  let selection = RecipientSelection(
    for: try schedule(labels: ["macos"]), in: next, prekeys: prekeys, at: start)
  #expect(selection.prekeys.isEmpty)
  #expect(selection.withoutPrekey == [Fleet.mac, Fleet.otherMac])
}

@Test(.timeLimit(.minutes(1))) func theNewestPrekeyOfANodeIsChosen() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let older = try fleet.verifiedPrekeys(for: [Fleet.mac], under: fleet.roster, issuedAt: now - 60)
  let newer = try fleet.verifiedPrekeys(for: [Fleet.mac], under: fleet.roster, issuedAt: now - 30)
  for prekeys in [older + newer, newer + older] {
    let selection = RecipientSelection(
      for: try schedule(labels: ["macos"]), in: fleet.roster, prekeys: prekeys, at: now)
    #expect(selection.prekeys.map(\.prekeyID) == newer.map(\.prekeyID))
  }
}

/// Copies that tie on every time and id, a mirrored one and one reusing the unique id with another key, are chosen
/// between by their bytes, so every order of arrival gives the same choice.
@Test(.timeLimit(.minutes(1))) func theChoiceNeverDependsOnTheOrderPrekeysArriveIn() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let verifier = PrekeyVerifier(roster: fleet.roster, highestEpochSeen: 1, clock: fleet.clock)
  let uniqueID = SignedObjectHeader.newUniqueID()
  let original = try fleet.prekey(
    for: Fleet.mac, key: try PrekeyPrivateKey(), issuedAt: now, uniqueID: uniqueID)
  let reused = try fleet.prekey(
    for: Fleet.mac, key: try PrekeyPrivateKey(), issuedAt: now, uniqueID: uniqueID)
  let prekeys = try [original, try mirrored(original), reused].map { try verifier.check($0) }
  let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
  let chosen = try orders.map { order in
    RecipientSelection(
      for: try schedule(labels: ["macos"]), in: fleet.roster, prekeys: order.map { prekeys[$0] }, at: now
    ).prekeys.map(\.encoded)
  }
  #expect(Set(chosen).count == 1)
  #expect(chosen.first?.count == 1)
}

@Test(.timeLimit(.minutes(1))) func aSelectionSealsABoxEveryRecipientOpens() throws {
  let fleet = try Fleet()
  let keys = try [Fleet.mac, Fleet.otherMac].map { _ in try PrekeyPrivateKey() }
  let prekeys = try zip([Fleet.mac, Fleet.otherMac], keys).map { node, key in
    try fleet.verifiedPrekey(for: node, key: key, under: fleet.roster)
  }
  let selection = RecipientSelection(
    for: try schedule(labels: ["macos"]), in: fleet.roster, prekeys: prekeys, at: fleet.clock.unixSeconds)
  let binding = binding(fleet)
  let box = try SealedBox.seal(Data("payload".utf8), to: selection.recipients, binding: binding)
  for (prekey, key) in zip(prekeys, keys) {
    let opened = try SealedBox(parsing: box).open(
      as: prekey.node, binding: binding, minimumSuite: .compositeMLDSA65ECDSAP256,
      privateKey: { $0 == prekey.prekeyID ? key : nil })
    #expect(opened == Data("payload".utf8))
  }
}

// MARK: - Helpers

private func schedule(jobClass: String = "build", labels: [String]? = nil) throws -> ValidSchedule {
  try JobSpecBody(
    schedule: Schedule(
      jobClass: jobClass, nodeLabels: labels, resources: ResourceRequest(memoryBytes: 1 << 20),
      retrySafety: .idempotent, maxRuntimeSeconds: 60),
    payload: Data()
  ).validated()
}

private func binding(_ fleet: Fleet) -> SealBinding {
  SealBinding(
    purpose: .jobPayload, fleetID: Fleet.fleetID, signer: .rosterKey(Fleet.laptop),
    uniqueID: SignedObjectHeader.newUniqueID())
}

extension Fleet {
  /// `node`'s prekey with `key`, checked against `roster` as a submitter checks it.
  func verifiedPrekey(
    for node: String, key: PrekeyPrivateKey, under roster: VerifiedRoster, issuedAt: Int64? = nil,
    lifetime: Int64 = 86_400
  ) throws -> VerifiedPrekey {
    try PrekeyVerifier(roster: roster, highestEpochSeen: roster.document.epoch, clock: clock).check(
      prekey(for: node, key: key, issuedAt: issuedAt, lifetime: lifetime))
  }

  func verifiedPrekeys(
    for nodes: [String], under roster: VerifiedRoster, issuedAt: Int64? = nil, lifetime: Int64 = 86_400
  ) throws -> [VerifiedPrekey] {
    try nodes.map { node in
      try verifiedPrekey(
        for: node, key: try PrekeyPrivateKey(), under: roster, issuedAt: issuedAt, lifetime: lifetime)
    }
  }
}

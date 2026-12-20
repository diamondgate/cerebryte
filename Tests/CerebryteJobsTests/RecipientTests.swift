import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

/// Every node of the test fleet, sorted by bytes as a box lists them.
private let allNodes = [Fleet.linux, Fleet.mac, Fleet.otherMac, Fleet.vault]

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyNodeWhoseGrantCoversTheJobIsARecipient() throws {
  let fleet = try Fleet()
  let prekeys = try fleet.verifiedPrekeys(for: allNodes, under: fleet.roster)
  let selection = RecipientSelection(
    for: try schedule(), in: fleet.roster, prekeys: prekeys, at: fleet.clock.unixSeconds)
  #expect(selection.prekeys.map(\.node) == allNodes)
  #expect(selection.leftOut.isEmpty)
  #expect(selection.recipients.map(\.id) == allNodes)
}

/// The coordinator's identity is a node, but routing is not running jobs: it is never a recipient, nor left out for
/// want of a prekey.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeThatOnlyRoutesIsNeverARecipient() throws {
  let fleet = try Fleet()
  let roster = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = [RoleBinding(role: "coordinator", scope: nil, expires: nil)]
    }
  }
  let prekeys = try fleet.verifiedPrekeys(for: allNodes, under: roster)
  let selection = RecipientSelection(
    for: try schedule(), in: roster, prekeys: prekeys, at: fleet.clock.unixSeconds)
  #expect(selection.prekeys.map(\.node) == [Fleet.mac, Fleet.otherMac, Fleet.vault])
  #expect(selection.leftOut.isEmpty)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyLabelTheJobAsksForMustBeTheNodes() throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func suspendedExpiredAndUngrantedNodesAreLeftOut() throws {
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
  #expect(selection.leftOut.isEmpty)
  // The narrower grant covers its own class.
  #expect(
    RecipientSelection(for: try schedule(jobClass: "test-unit"), in: roster, prekeys: prekeys, at: now)
      .prekeys.map(\.node) == [Fleet.linux, Fleet.vault])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCoveredNodeWithoutAValidPrekeyIsLeftOutAndReported() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let prekeys = try fleet.verifiedPrekeys(for: [Fleet.mac], under: fleet.roster)
  let selection = RecipientSelection(for: try schedule(), in: fleet.roster, prekeys: prekeys, at: now)
  #expect(selection.prekeys.map(\.node) == [Fleet.mac])
  #expect(selection.leftOut == withoutPrekey([Fleet.linux, Fleet.otherMac, Fleet.vault]))
}

/// A node whose roster caps can never hold the job's resources is left out and reported, prekey or not: placement
/// would never offer it the job. A dimension the roster leaves uncapped holds anything a node can report.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeWhoseCapsCanNeverHoldTheJobIsLeftOutAndReported() throws {
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let roster = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices {
      switch document.identities[index].id {
      case Fleet.mac:
        document.identities[index].capacityCaps = CapacityCaps(memoryBytes: 1 << 30, cpuMillis: 1000, gpus: 0)
      case Fleet.otherMac:
        document.identities[index].capacityCaps = CapacityCaps(
          memoryBytes: 8 << 30, cpuMillis: 1000, macosVMSlots: 1)
      default: break
      }
    }
  }
  let prekeys = try fleet.verifiedPrekeys(for: [Fleet.mac], under: roster)
  func selection(_ resources: ResourceRequest) throws -> RecipientSelection {
    RecipientSelection(
      for: try schedule(labels: ["macos"], resources: resources), in: roster, prekeys: prekeys, at: now)
  }
  let tooSmall = RecipientSelection.LeftOut.Reason.capsTooSmall
  let noPrekey = RecipientSelection.LeftOut.Reason.noValidPrekey
  // mac-1 holds a prekey and mac-2 none, so mac-2 shows which reason comes first.
  let cases: [(ResourceRequest, [String], [RecipientSelection.LeftOut])] = [
    (ResourceRequest(memoryBytes: 1 << 30), [Fleet.mac], [.init(node: Fleet.otherMac, reason: noPrekey)]),
    (
      ResourceRequest(memoryBytes: (1 << 30) + 1), [],
      [.init(node: Fleet.mac, reason: tooSmall), .init(node: Fleet.otherMac, reason: noPrekey)]
    ),
    (
      ResourceRequest(memoryBytes: 1 << 20, gpus: 1), [],
      [.init(node: Fleet.mac, reason: tooSmall), .init(node: Fleet.otherMac, reason: noPrekey)]
    ),
    (
      ResourceRequest(memoryBytes: 1 << 20, macosVMSlots: 2), [Fleet.mac],
      [.init(node: Fleet.otherMac, reason: tooSmall)]
    ),
    (
      ResourceRequest(memoryBytes: (8 << 30) + 1), [],
      [.init(node: Fleet.mac, reason: tooSmall), .init(node: Fleet.otherMac, reason: tooSmall)]
    ),
  ]
  for (resources, recipients, leftOut) in cases {
    let chosen = try selection(resources)
    #expect(chosen.prekeys.map(\.node) == recipients, "\(resources)")
    #expect(chosen.leftOut == leftOut, "\(resources)")
  }
  // CPU is not placed on yet, so it never leaves a node out.
  #expect(
    try selection(ResourceRequest(memoryBytes: 1 << 20, cpuMillis: 64_000)).prekeys.map(\.node) == [Fleet.mac]
  )
  #expect(tooSmall.rawValue == "caps_too_small")
  #expect(noPrekey.rawValue == "no_valid_prekey")
  #expect(throws: SealingError.noRecipients) {
    try SealedBox.seal(
      Data("payload".utf8), to: try selection(ResourceRequest(memoryBytes: 16 << 30)).recipients,
      binding: binding(fleet))
  }
}

/// With nobody left, there is nothing to seal to, and never a cleartext fallback.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func withNoRecipientLeftNothingIsSealed() throws {
  let fleet = try Fleet()
  let selection = RecipientSelection(
    for: try schedule(), in: fleet.roster, prekeys: [], at: fleet.clock.unixSeconds)
  #expect(selection.prekeys.isEmpty)
  #expect(selection.leftOut == withoutPrekey(allNodes))
  #expect(throws: SealingError.noRecipients) {
    try SealedBox.seal(Data("payload".utf8), to: selection.recipients, binding: binding(fleet))
  }
}

/// A prekey counts only while it can be sealed to: within its validity at the selection's time, give or take the
/// clock tolerance, and checked against the very roster selected from.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyAPrekeyValidNowAndCheckedAgainstThisRosterCounts() throws {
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
  #expect(selection.leftOut == withoutPrekey([Fleet.mac, Fleet.otherMac]))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theNewestPrekeyOfANodeIsChosen() throws {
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
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theChoiceNeverDependsOnTheOrderPrekeysArriveIn() throws {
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

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSelectionSealsABoxEveryRecipientOpens() throws {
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

private func withoutPrekey(_ nodes: [String]) -> [RecipientSelection.LeftOut] {
  nodes.map { RecipientSelection.LeftOut(node: $0, reason: .noValidPrekey) }
}

private func schedule(
  jobClass: String = "build", labels: [String]? = nil,
  resources: ResourceRequest = ResourceRequest(memoryBytes: 1 << 20)
) throws -> ValidSchedule {
  try JobSpecBody(
    schedule: Schedule(
      jobClass: jobClass, nodeLabels: labels, resources: resources,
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

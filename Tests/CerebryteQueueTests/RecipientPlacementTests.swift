import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// Recipient selection and the coordinator's placement answer alike: over generated rosters and jobs, the nodes a
/// job is sealed to (every node holding a valid prekey) are exactly the nodes the queue would ever offer it to. Each
/// node reports the most a node can, so only its roster caps limit what it is offered.
@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3] as [UInt64])
func recipientsAreTheNodesPlacementWouldOfferTheJobTo(seed: UInt64) async throws {
  var generator = RecipientSeededGenerator(state: seed)
  let fleet = try Fleet()
  let now = fleet.clock.unixSeconds
  let nodes = [Fleet.vault, Fleet.mac, Fleet.otherMac, Fleet.linux]
  let encodedPrekeys = try nodes.map { try fleet.prekey(for: $0, key: try PrekeyPrivateKey()) }
  var selectionSizes: Set<Int> = []
  var reasons: Set<RecipientSelection.LeftOut.Reason> = []
  for round in 0..<12 {
    let roster = try fleet.successor(of: fleet.roster) { document in
      randomize(&document, nodes: nodes, now: now, using: &generator)
    }
    let schedule = Schedule(
      jobClass: ["build", "test-unit", "deploy"].randomElement(using: &generator) ?? "build",
      nodeLabels: labelPool.filter { _ in Int.random(in: 0..<4, using: &generator) == 0 },
      resources: ResourceRequest(
        memoryBytes: [1 << 20, 2 << 30, 16 << 30].randomElement(using: &generator) ?? 1 << 20,
        gpus: [nil, 0, 1].randomElement(using: &generator) ?? nil,
        macosVMSlots: [nil, 0, 1, 2].randomElement(using: &generator) ?? nil),
      retrySafety: .idempotent, maxRuntimeSeconds: 60)
    let prekeyVerifier = PrekeyVerifier(roster: roster, highestEpochSeen: 1, clock: fleet.clock)
    let prekeys = encodedPrekeys.compactMap { try? prekeyVerifier.check($0) }
    let selected = RecipientSelection(
      for: try JobSpecBody(schedule: schedule, payload: Data()).validated(), in: roster, prekeys: prekeys,
      at: now)
    let spec = try fleet.jobSpec(schedule: schedule, sealedTo: nodes)
    var offered: [String] = []
    for node in nodes where try await placementOffers(spec, to: node, under: roster) {
      offered.append(node)
    }
    #expect(
      Set(selected.prekeys.map(\.node)) == Set(offered),
      "seed \(seed) round \(round): \(schedule.jobClass) \(schedule.nodeLabels ?? []) \(schedule.resources)")
    #expect(Set(selected.prekeys.map(\.node)).isDisjoint(with: selected.leftOut.map(\.node)))
    selectionSizes.insert(selected.prekeys.count)
    reasons.formUnion(selected.leftOut.map(\.reason))
  }
  // Every seed reaches both a job nobody is offered and one somebody is, and leaves a node out for its caps alone.
  #expect(selectionSizes.contains(0) && selectionSizes.contains { $0 > 0 }, "seed \(seed): \(selectionSizes)")
  #expect(reasons.contains(.capsTooSmall), "seed \(seed)")
}

private let labelPool = ["apple-silicon", "macos", "linux", "gpu"]

/// A fresh queue holding `roster` and the job: whether `node`, after a heartbeat, is offered it. Any refusal
/// along the way counts as not offered.
private func placementOffers(_ spec: Data, to node: String, under roster: VerifiedRoster) async throws -> Bool
{
  let fleet = try Fleet()
  let harness = try Harness(
    roster: RosterHolder(fleet: fleet.fleetTrust, RosterHolder.Trust(roster: roster, highestEpochSeen: 1)))
  _ = try await harness.submit(spec)
  guard (try? await harness.heartbeat(node, capacity: .largestReportable)) != nil else { return false }
  return (try? await harness.claim(node)) != nil
}

/// Statuses, expiries, labels, bindings and caps for each node; the vault node stays active, as every roster needs.
private func randomize(
  _ document: inout RosterDocument, nodes: [String], now: Int64,
  using generator: inout RecipientSeededGenerator
) {
  func grant(_ permission: String, _ scope: GrantScope = GrantScope()) -> Grant {
    Grant(permission: permission, scope: scope, condition: .none)
  }
  document.roles += [
    RosterRole(
      name: "build-runner", builtin: false,
      grants: [grant("node.jobs.run", GrantScope(jobClasses: ["build"])), grant("node.heartbeat")]),
    RosterRole(
      name: "mac-test-runner", builtin: false,
      grants: [
        grant("node.jobs.run", GrantScope(jobClasses: ["test*"], nodeLabels: ["macos"])),
        grant("node.heartbeat"),
      ]),
    RosterRole(name: "heartbeat-only", builtin: false, grants: [grant("node.heartbeat")]),
  ]
  let bindings: [[RoleBinding]] = [
    [RoleBinding(role: "worker", scope: nil, expires: nil)],
    [RoleBinding(role: "worker", scope: GrantScope(nodeLabels: ["linux"]), expires: nil)],
    [RoleBinding(role: "worker", scope: nil, expires: now - 1)],
    [RoleBinding(role: "build-runner", scope: nil, expires: nil)],
    [RoleBinding(role: "mac-test-runner", scope: nil, expires: nil)],
    [RoleBinding(role: "heartbeat-only", scope: nil, expires: nil)],
  ]
  for index in document.identities.indices where nodes.contains(document.identities[index].id) {
    let isVault = document.identities[index].id == Fleet.vault
    document.identities[index].labels = labelPool.filter { _ in Bool.random(using: &generator) }
    document.identities[index].bindings = bindings.randomElement(using: &generator) ?? []
    document.identities[index].capacityCaps = CapacityCaps(
      memoryBytes: [1 << 30, 8 << 30, 64 << 30].randomElement(using: &generator) ?? 1 << 30, cpuMillis: 1000,
      gpus: [nil, 0, 1].randomElement(using: &generator) ?? nil,
      macosVMSlots: [nil, 0, 1, 2].randomElement(using: &generator) ?? nil)
    if !isVault {
      document.identities[index].status = Int.random(in: 0..<4, using: &generator) == 0 ? .suspended : .active
      document.identities[index].expires = [nil, now - 1, now + 1000].randomElement(using: &generator) ?? nil
    }
  }
}

/// SplitMix64, so a failing seed replays the same rosters and jobs.
private struct RecipientSeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

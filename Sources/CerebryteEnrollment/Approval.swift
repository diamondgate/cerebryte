import CerebryteProtocol
import Foundation

// What an approval may grant (docs/spec/enrollment.md, "Approval" and "Ceiling").

extension EnrollmentGrant {
  /// Whether `approved` is this token's grant or a narrowing of it. Kind, id, owner, device class and the
  /// superseded id are fixed. Labels and bindings may only be dropped; a binding's scope may only keep, drop literal
  /// entries from, or newly restrict a dimension, since containment between patterns is not shown. Expiries may be
  /// added or brought earlier, caps lowered or added, and a vault node made an ordinary one.
  func admits(_ approved: EnrollmentGrant) -> Bool {
    guard approved.kind == kind, approved.id == id, approved.owner == owner,
      approved.deviceClass == deviceClass, approved.supersedes == supersedes,
      Set(approved.labels).isSubset(of: labels),
      approved.bindings.allSatisfy({ binding in bindings.contains { $0.admits(binding) } }),
      Self.isWithin(approved.expires, expires),
      approved.vaultNode == vaultNode || !approved.vaultNode
    else { return false }
    switch (capacityCaps, approved.capacityCaps) {
    case (nil, nil): return true
    case (let caps?, let narrowed?): return caps.admits(narrowed)
    default: return false
    }
  }

  /// An expiry or cap: anything under none, else one at most `bound`.
  static func isWithin(_ value: Int64?, _ bound: Int64?) -> Bool {
    guard let bound else { return true }
    return value.map { $0 <= bound } ?? false
  }

  /// The relay marks the identity this grant adds carries when approved under `roster`: those of the identity it
  /// supersedes there, which that identity gives up (docs/spec/enrollment.md, "Replacement"). None when it
  /// supersedes nothing, or an identity with no mark.
  public func relayMarks(carriedIn roster: RosterDocument) -> [RelayUse]? {
    supersedes.flatMap { id in roster.identities.first { $0.id == id }?.relay }
  }

  /// The marks the identity this grant adds carries from `roster` but may not hold under the roster's rule for its
  /// kind. A supersede never drops a mark, so a grant with any is refused: the operator clears them first.
  public func relayMarksItCannotHold(carriedIn roster: RosterDocument) -> [RelayUse] {
    (relayMarks(carriedIn: roster) ?? []).filter { !$0.isAllowed(on: kind, isVaultNode: vaultNode) }
  }
}

extension RoleBinding {
  fileprivate func admits(_ approved: RoleBinding) -> Bool {
    guard approved.role == role, EnrollmentGrant.isWithin(approved.expires, expires) else {
      return false
    }
    guard let scope else { return approved.scope?.own != false }
    guard let narrowed = approved.scope else { return false }
    return scope.admits(narrowed)
  }
}

extension GrantScope {
  fileprivate func admits(_ approved: GrantScope) -> Bool {
    let lists: [([String]?, [String]?)] = [
      (jobClasses, approved.jobClasses), (tiers, approved.tiers), (nodeLabels, approved.nodeLabels),
      (repos, approved.repos), (templates, approved.templates), (endpoints, approved.endpoints),
    ]
    // `own` is `true` or absent; `false` means nothing and a roster refuses it.
    let ownKept = approved.own != false && (own == nil || approved.own == true)
    return ownKept
      && lists.allSatisfy { granted, narrowed in
        guard let granted else { return true }
        return narrowed.map { Set($0).isSubset(of: granted) } ?? false
      }
  }
}

extension CapacityCaps {
  fileprivate func admits(_ approved: CapacityCaps) -> Bool {
    [
      (memoryBytes, approved.memoryBytes), (cpuMillis, approved.cpuMillis), (gpus, approved.gpus),
      (macosVMSlots, approved.macosVMSlots),
    ].allSatisfy { granted, narrowed in EnrollmentGrant.isWithin(narrowed, granted) }
  }
}

/// The ceiling on what a request confirmed remotely, or holding a software key, may be granted: nothing above the
/// lowest ceremony level, and no vault role. The device's word for how it is confirmed and how its keys are held
/// can only lower what it gets.
enum EnrollmentCeiling {
  static func applies(to claim: EnrollmentClaim) -> Bool {
    let protections = [claim.identityKey.protection] + (claim.presenceKey.map { [$0.protection] } ?? [])
    return claim.confirmation == .remote
      || protections.contains { $0.mldsa == .software || $0.ecdsa == .software }
  }

  /// Whether `grant`, bound under `roster`'s roles and tiers, goes above the ceiling: a vault node, a console, a role
  /// holding a permission whose floor needs any condition (the device, the vault or the console) at every tier or at
  /// the lowest ceremony level, or a permission whose floor is set by tier not held to the lowest level. Such a
  /// permission is held there when the binding has its own tier list and every entry is the name of a current tier
  /// whose ceremony is `auto`. The binding narrows every tier list of its role, so the role's own lists may use
  /// patterns. A roster's tier names never hold `*`, so no pattern is such a name. `floors` gives each permission's
  /// floor, by name: the catalog's.
  static func isExceeded(
    by grant: EnrollmentGrant, in roster: RosterDocument, floors: [String: PermissionFloor] = catalogFloors
  ) -> Bool {
    guard !grant.vaultNode, grant.kind != .console else { return true }
    let lowest = Set(roster.tiers.filter { $0.ceremony == .auto }.map(\.name))
    for binding in grant.bindings {
      // An unknown role grants nothing; the roster's own checks refuse it.
      guard let role = roster.roles.first(where: { $0.name == binding.role }) else { continue }
      for roleGrant in role.grants {
        // A permission outside the catalog loads but never matches, so it grants nothing.
        guard let floor = floors[roleGrant.permission] else { continue }
        if Self.isRaised(floor) { return true }
        guard case .byTier = floor else { continue }
        guard let tiers = binding.scope?.tiers, tiers.allSatisfy(lowest.contains) else { return true }
      }
    }
    return false
  }

  static let catalogFloors = Dictionary(
    uniqueKeysWithValues: Permission.catalog.map { ($0.name, $0.floor) })

  /// A floor that needs a condition whatever the tier, or at the lowest level already. Any other floor set by tier
  /// is judged by the tiers a grant reaches.
  private static func isRaised(_ floor: PermissionFloor) -> Bool {
    switch floor {
    case .condition(let condition): condition != .none
    case .byTier(let tiers): tiers.requirement(for: .auto) != .condition(.none)
    }
  }
}

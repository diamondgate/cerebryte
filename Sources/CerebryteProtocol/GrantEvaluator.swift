import Foundation

/// What a request acts on, per scope dimension (docs/spec/grants.md). `nil` means the request does not supply
/// that attribute, and a grant restricting it does not match.
public struct RequestAttributes: Equatable, Sendable {
  /// The job class acted on.
  public var jobClass: String?
  /// Where the action takes effect: the roster labels of the node that runs the work. Covered when at least one
  /// label is.
  public var nodeLabels: Set<String>?
  /// Whether the object acted on is the subject's own.
  public var own: Bool?

  public init(jobClass: String? = nil, nodeLabels: Set<String>? = nil, own: Bool? = nil) {
    self.jobClass = jobClass
    self.nodeLabels = nodeLabels
    self.own = own
  }
}

/// What a request proves beyond its signer, and under which roster it was checked. Built only from a verified
/// signed object, or as ``none``, so a caller cannot claim a presence signature that was never verified.
public struct AuthorizationEvidence: Sendable {
  /// A presence-key signature by the request's own signer, verified with the object.
  let presence: Bool
  /// The content hash of the roster the object's signers were resolved in. Nil for ``none``, which proves
  /// nothing and so fits any roster.
  let rosterContentHash: Data?

  /// Nothing beyond the subject: a request read over a session.
  public static let none = AuthorizationEvidence(presence: false, rosterContentHash: nil)

  init(presence: Bool, rosterContentHash: Data?) {
    self.presence = presence
    self.rosterContentHash = rosterContentHash
  }

  public init(_ checked: CheckedObject) {
    self.init(header: checked.object.header, rosterContentHash: checked.rosterContentHash)
  }

  /// A repeat's own signatures were verified again, so it proves what the first copy proved.
  public init(_ repeated: RepeatedObject) {
    self.init(header: repeated.object.header, rosterContentHash: repeated.rosterContentHash)
  }

  private init(header: SignedObjectHeader, rosterContentHash: Data) {
    presence = header.presenceSigner != nil && header.presenceSigner == header.signer
    self.rosterContentHash = rosterContentHash
  }
}

public enum AuthorizationDecision: Equatable, Sendable {
  case allowed
  case denied(AuthorizationDenial)
}

/// Why a request was not allowed. Raw values are stable and suitable as metric labels.
public enum AuthorizationDenial: String, Error, Equatable, Sendable, CaseIterable {
  /// The evidence was checked against another roster than the one evaluated.
  case evidenceRosterMismatch = "evidence_roster_mismatch"
  /// The permission's floor depends on tier ceremonies, which this engine does not evaluate yet.
  case conditionNotSupported = "condition_not_supported"
  case unknownSubject = "unknown_subject"
  /// The subject is suspended, revoked or past its expiry.
  case subjectNotActive = "subject_not_active"
  /// No binding of the subject, live or expired, reaches a grant of the permission.
  case permissionNotGranted = "permission_not_granted"
  /// Only expired bindings reach a grant of the permission.
  case bindingExpired = "binding_expired"
  /// Live grants of the permission exist, but none covers the request.
  case outOfScope = "out_of_scope"
  /// The condition needs a presence signature by the signer, and there is none.
  case presenceRequired = "presence_required"
  /// The presence signature is by a key held entirely in software, which cannot prove a touch.
  case presenceKeyNotHardware = "presence_key_not_hardware"
  case vaultApprovalRequired = "vault_approval_required"
  case consoleRequired = "console_required"
}

/// Matches a subject's roster grants against a permission, the request's attributes and its evidence
/// (docs/spec/grants.md). A pure function of its inputs: no clock, no I/O, and allow or deny never depends on the
/// order of roles, grants or bindings.
public struct GrantEvaluator: Sendable {
  private let document: RosterDocument
  private let contentHash: Data

  public init(roster: VerifiedRoster) {
    self.init(document: roster.document, contentHash: roster.contentHash)
  }

  /// For a document that has already been verified, or test vectors that specify evaluation alone.
  init(document: RosterDocument, contentHash: Data) {
    self.document = document
    self.contentHash = contentHash
  }

  public func evaluate(
    _ permission: Permission, by subject: String, attributes: RequestAttributes,
    evidence: AuthorizationEvidence,
    at now: Int64
  ) -> AuthorizationDecision {
    decide(permission, by: subject, attributes: attributes, evidence: evidence, at: now)
  }

  /// Whether the subject holds the permission through some live grant whose condition is met, whatever its
  /// scope: for requests that name no object yet, such as a claim for work.
  public func holds(
    _ permission: Permission, by subject: String, evidence: AuthorizationEvidence, at now: Int64
  ) -> AuthorizationDecision {
    decide(permission, by: subject, attributes: nil, evidence: evidence, at: now)
  }

  /// - Parameter attributes: nil to skip the scope check.
  private func decide(
    _ permission: Permission, by subject: String, attributes: RequestAttributes?,
    evidence: AuthorizationEvidence,
    at now: Int64
  ) -> AuthorizationDecision {
    guard evidence.rosterContentHash.map({ $0 == contentHash }) ?? true else {
      return .denied(.evidenceRosterMismatch)
    }
    guard case .condition(let floor) = permission.floor else { return .denied(.conditionNotSupported) }
    guard let identity = document.identities.first(where: { $0.id == subject }) else {
      return .denied(.unknownSubject)
    }
    guard identity.status == .active, identity.expires.map({ now <= $0 }) ?? true else {
      return .denied(.subjectNotActive)
    }
    var granted = false
    var covering: [Grant] = []
    var live = false
    for binding in identity.bindings {
      guard let role = document.roles.first(where: { $0.name == binding.role }) else { continue }
      for grant in role.grants where grant.permission == permission.name {
        granted = true
        guard binding.expires.map({ now <= $0 }) ?? true else { continue }
        live = true
        if let attributes {
          guard Self.covers(grant.scope, attributes, on: Set(ScopeDimension.allCases)) else { continue }
          // A binding narrows only the dimensions this permission has; its other restrictions are for the
          // role's other grants.
          if let narrowing = binding.scope, !Self.covers(narrowing, attributes, on: permission.scopes) {
            continue
          }
        }
        covering.append(grant)
      }
    }
    guard granted else { return .denied(.permissionNotGranted) }
    guard live else { return .denied(.bindingExpired) }
    guard let first = covering.first else { return .denied(.outOfScope) }
    if covering.contains(where: { unmetRequirement([floor, $0.condition], of: identity, evidence) == nil }) {
      return .allowed
    }
    return .denied(unmetRequirement([floor, first.condition], of: identity, evidence) ?? .outOfScope)
  }

  /// The strictest of the conditions applies, which is all of them: the first one not met, in a fixed order.
  private func unmetRequirement(
    _ conditions: [GrantCondition], of identity: RosterIdentity, _ evidence: AuthorizationEvidence
  ) -> AuthorizationDenial? {
    if conditions.contains(.device) {
      guard evidence.presence, let presenceKey = identity.presenceKey else { return .presenceRequired }
      // A composite signature needs both halves, so one presence-gated hardware half proves the touch.
      let protection = presenceKey.protection
      guard protection.mldsa == .hardware || protection.ecdsa == .hardware else {
        return .presenceKeyNotHardware
      }
    }
    // No evidence of a vault approval or of the vault console's local transport exists outside the vault.
    if conditions.contains(.vault) { return .vaultApprovalRequired }
    if conditions.contains(.console) { return .consoleRequired }
    return nil
  }

  private static func covers(
    _ scope: GrantScope, _ attributes: RequestAttributes, on dimensions: Set<ScopeDimension>
  ) -> Bool {
    dimensions.allSatisfy { dimension in
      switch dimension {
      case .jobClasses:
        guard let entries = scope.jobClasses else { return true }
        return attributes.jobClass.map { ScopePattern.matches($0, anyOf: entries) } ?? false
      case .nodeLabels:
        guard let entries = scope.nodeLabels else { return true }
        return attributes.nodeLabels?.contains { ScopePattern.matches($0, anyOf: entries) } ?? false
      case .tiers: return scope.tiers == nil
      case .repos: return scope.repos == nil
      case .templates: return scope.templates == nil
      case .endpoints: return scope.endpoints == nil
      case .own: return scope.own == nil || attributes.own == true
      }
    }
  }
}

/// Scope entries: an exact value, or a prefix followed by one trailing `*`. Compared as bytes, never as text, so
/// no Unicode equivalence or case folding applies.
enum ScopePattern {
  static func matches(_ value: String, pattern: String) -> Bool {
    let entry = Array(pattern.utf8)
    if entry.last == UInt8(ascii: "*") { return value.utf8.starts(with: entry.dropLast()) }
    return value.utf8.elementsEqual(entry)
  }

  static func matches(_ value: String, anyOf entries: [String]) -> Bool {
    entries.contains { matches(value, pattern: $0) }
  }
}

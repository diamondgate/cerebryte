import Crypto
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
  /// The secret tiers the work will lease. Covered when every one is; naming none is covered.
  public var tiers: Set<String>?
  /// The repositories the work uses, as `host/owner/name`. Covered when every one is; naming none is covered.
  public var repos: Set<String>?
  /// The model route the request names.
  public var route: String?

  public init(
    jobClass: String? = nil, nodeLabels: Set<String>? = nil, own: Bool? = nil, tiers: Set<String>? = nil,
    repos: Set<String>? = nil, route: String? = nil
  ) {
    self.jobClass = jobClass
    self.nodeLabels = nodeLabels
    self.own = own
    self.tiers = tiers
    self.repos = repos
    self.route = route
  }
}

/// What a request proves beyond its signer, and under which roster it was checked. Built only from a verified
/// signed object, or as ``none``, so a caller cannot claim a presence signature that was never verified; within the
/// package also from a ``RecordedPresence``, which only the evaluator records from such an object.
public struct AuthorizationEvidence: Sendable {
  /// A presence-key signature by the request's own signer, verified with the object.
  let presence: Bool
  /// A presence signature recorded when a model request's start was verified, for its checks under later rosters;
  /// nil otherwise.
  let recorded: RecordedPresence?
  /// The content hash of the roster the object's signers were resolved in. Nil for ``none``, which proves
  /// nothing, and for a recorded presence, which the roster evaluated checks afresh: either fits any roster.
  let rosterContentHash: Data?

  /// Nothing beyond the subject: a request read over a session.
  public static let none = AuthorizationEvidence(presence: false, rosterContentHash: nil)

  /// The evidence of a model request's later checks: `recorded`, the presence signature its start carried, or nil
  /// for none. It names no roster, so it fits any, and the roster evaluated decides afresh whether the signer still
  /// holds the key that made it, and whether that key's protection proves a touch. It counts for `model.invoke`
  /// alone.
  package init(recorded: RecordedPresence?) {
    presence = false
    self.recorded = recorded
    rosterContentHash = nil
  }

  init(presence: Bool, rosterContentHash: Data?) {
    self.presence = presence
    recorded = nil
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
    recorded = nil
    self.rosterContentHash = rosterContentHash
  }
}

/// A presence signature by a model request's signer, verified with its start, recorded for the request's checks under
/// later rosters as the SHA-256 digest of the presence key that made it. Its initializers are this file's alone:
/// ``GrantEvaluator/recording(_:by:)`` makes one, from evidence verified under its roster, and
/// ``rehydrating(fromRow:)`` reads one back from the row the model gateway stored it in, its one caller (a test pins
/// that, and that no other code names this type's members or extends it). The digest is of a public key, so code
/// that could call ``rehydrating(fromRow:)`` with bytes of its own could make a credit: only the gateway's row may
/// give them. It counts only for `model.invoke`, and only while the roster evaluated holds the same key for the
/// signer.
package struct RecordedPresence: Equatable, Sendable {
  /// The SHA-256 digest of the presence key's RFC 10073 public key, as the roster encodes it.
  package let keyDigest: Data

  fileprivate init(keyDigest: Data) { self.keyDigest = keyDigest }

  /// The credit of a signature by `key`.
  fileprivate init(madeBy key: RosterPublicKey) { self.init(keyDigest: GrantEvaluator.digest(of: key)) }

  /// The credit the model gateway stored with a request's row, as ``keyDigest``: nil for anything but a SHA-256
  /// digest, which then credits nothing.
  package static func rehydrating(fromRow keyDigest: Data) -> RecordedPresence? {
    keyDigest.count == SHA256.byteCount ? RecordedPresence(keyDigest: keyDigest) : nil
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
  /// The permission's floor depends on the tiers the request names, and the request does not say: a question
  /// asked without a request, or a verifier that cannot see the tiers.
  case conditionNotSupported = "condition_not_supported"
  /// The request names a tier the roster does not define.
  case unknownTier = "unknown_tier"
  case unknownSubject = "unknown_subject"
  /// The subject is suspended, revoked or past its expiry.
  case subjectNotActive = "subject_not_active"
  /// No binding of the subject, live or expired, reaches a grant of the permission.
  case permissionNotGranted = "permission_not_granted"
  /// Only expired bindings reach a grant of the permission.
  case bindingExpired = "binding_expired"
  /// Live grants of the permission exist, but none covers the request.
  case outOfScope = "out_of_scope"
  /// The request names a tier whose ceremony only a template may use; no direct request can meet it.
  case templateRequired = "template_required"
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

  /// `evidence`, checked under this roster, recorded for the checks under later rosters of the model request it
  /// started: a presence signature by `subject` as the presence key this roster holds for it, so a roster that holds
  /// another key, or none, no longer credits it. Nil for evidence with no such signature, checked under another
  /// roster, or recorded already.
  package func recording(_ evidence: AuthorizationEvidence, by subject: String) -> RecordedPresence? {
    guard evidence.presence, evidence.rosterContentHash == contentHash,
      let key = document.identities.first(where: { $0.id == subject })?.presenceKey
    else { return nil }
    return RecordedPresence(madeBy: key)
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
    let floor: Set<FloorRequirement>
    do {
      floor = try requirements(of: permission.floor, naming: attributes?.tiers)
    } catch {
      return .denied(error)
    }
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
    func unmet(_ grant: Grant) -> AuthorizationDenial? {
      unmetRequirement(floor.union([.condition(grant.condition)]), of: identity, evidence, for: permission)
    }
    if covering.contains(where: { unmet($0) == nil }) { return .allowed }
    return .denied(unmet(first) ?? .outOfScope)
  }

  /// What the floor requires of a request naming `tiers`: every named tier's requirement.
  private func requirements(
    of floor: PermissionFloor, naming tiers: Set<String>?
  ) throws(AuthorizationDenial) -> Set<FloorRequirement> {
    switch floor {
    case .condition(let condition): return [.condition(condition)]
    case .byTier(let byCeremony):
      guard let tiers else { throw .conditionNotSupported }
      var requirements: Set<FloorRequirement> = []
      for name in tiers {
        guard let tier = document.tiers.first(where: { $0.name == name }) else { throw .unknownTier }
        requirements.insert(byCeremony.requirement(for: tier.ceremony))
      }
      return requirements
    }
  }

  /// The strictest of the requirements applies, which is all of them: the first one not met, in a fixed order.
  /// A template comes first, since nothing else the client could add would meet it.
  private func unmetRequirement(
    _ requirements: Set<FloorRequirement>, of identity: RosterIdentity, _ evidence: AuthorizationEvidence,
    for permission: Permission
  ) -> AuthorizationDenial? {
    if requirements.contains(.template) { return .templateRequired }
    if requirements.contains(.condition(.device)) {
      guard let presenceKey = identity.presenceKey, Self.credits(evidence, to: presenceKey, for: permission)
      else { return .presenceRequired }
      // A composite signature needs both halves, so one presence-gated hardware half proves the touch.
      let protection = presenceKey.protection
      guard protection.mldsa == .hardware || protection.ecdsa == .hardware else {
        return .presenceKeyNotHardware
      }
    }
    // No evidence of a vault approval or of the vault console's local transport exists outside the vault.
    if requirements.contains(.condition(.vault)) { return .vaultApprovalRequired }
    if requirements.contains(.condition(.console)) { return .consoleRequired }
    return nil
  }

  /// Whether `evidence` holds a presence signature by `key` for `permission`: one verified with the request's object,
  /// or one recorded with a model request's start, which counts for `model.invoke` alone, and only for the key that
  /// made it, so rotating the key ends the credit.
  private static func credits(
    _ evidence: AuthorizationEvidence, to key: RosterPublicKey, for permission: Permission
  ) -> Bool {
    guard let recorded = evidence.recorded else { return evidence.presence }
    return permission == .modelInvoke && recorded.keyDigest == digest(of: key)
  }

  /// What a recorded presence names its key by: the SHA-256 digest of its RFC 10073 public key.
  fileprivate static func digest(of key: RosterPublicKey) -> Data { Data(SHA256.hash(data: key.publicKey)) }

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
      case .tiers: return covers(attributes.tiers, scope.tiers)
      case .repos: return covers(attributes.repos, scope.repos)
      case .templates: return scope.templates == nil
      case .endpoints: return scope.endpoints == nil
      case .modelRoutes:
        guard let entries = scope.modelRoutes else { return true }
        return attributes.route.map { ScopePattern.matches($0, anyOf: entries) } ?? false
      case .own: return scope.own == nil || attributes.own == true
      }
    }
  }

  /// The rule for what a request uses: every value it names must match an entry, and naming none is covered.
  private static func covers(_ values: Set<String>?, _ entries: [String]?) -> Bool {
    guard let entries else { return true }
    return values?.allSatisfy { ScopePattern.matches($0, anyOf: entries) } ?? false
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

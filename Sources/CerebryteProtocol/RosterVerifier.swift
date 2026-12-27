import CerebryteCore
import Foundation

/// Why a roster was refused. ``reason`` is a stable string suitable as a metric label.
public enum RosterRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// The header's roster version is not the version being replaced (the current one, or 0 for a first roster).
  case notBasedOnCurrentRoster
  /// The signatures are valid but not the ones the trust mode and current roster require.
  case signersNotAuthorized
  /// The current roster was accepted under the other trust mode; rosters never chain across modes.
  case trustModeMismatch
  /// A production verifier has no roster yet and no enrollment anchor to accept a first one.
  case genesisNotAnchored
  /// A first roster does not list the anchored vault node and console keys, or does not name the anchored
  /// vault node in `vault_nodes`.
  case anchorMismatch
  /// The anchored vault node or console is not active (suspended, revoked or expired) in a first roster.
  case anchorNotActive
  /// The body is not JSON text (RFC 8259, UTF-8, no byte-order mark) or not a roster document.
  case malformedBody
  /// An object in the body has two members with the same name (RFC 7493).
  case duplicateMemberName
  /// A member name, after escapes are resolved, is not ASCII.
  case nonASCIIMemberName
  /// A number is written with a fraction or exponent; every roster number is an integer.
  case nonIntegerNumber
  /// The body has a field this engine does not know. Ignoring it could loosen a newer roster's rules.
  case unknownField
  /// An integer is outside 0 to 2^53 − 1 (RFC 7493).
  case integerOutOfRange
  /// The body's fleet or epoch differs from the signed header's.
  case headerMismatch
  /// The epoch is older than the current roster's.
  case epochRegressed
  /// A first roster must be version 1 with no previous hash.
  case invalidGenesis
  case versionNotIncreasing
  /// The previous hash is not the current roster's content hash.
  case chainBroken
  /// Issued more than the clock tolerance before the roster it replaces: a backdated successor.
  case issuedBeforePredecessor
  case unsupportedMinimumSuite
  /// `minimum_engine_version` is not a SemVer 2.0.0 version of at most 255 bytes.
  case invalidEngineVersion
  /// `minimum_engine_version` is above the running engine's version by SemVer precedence.
  case engineTooOld(minimum: String, engine: String)
  case invalidName
  case duplicateName
  /// An identity has one of ``RosterIdentity/reservedIDs``, which already name something else.
  case reservedName
  case unknownRole
  case unknownTier
  case invalidPattern
  case emptyScopeList
  /// `own` is `false`. Only `true` restricts; absent is unrestricted.
  case invalidScope
  /// A grant of a cataloged permission restricts a dimension that permission does not have, or a binding
  /// narrows a dimension none of its role's permissions has.
  case scopeNotAllowed
  /// A grant of a node-only permission has a condition other than `none`: nodes act unattended, so no
  /// condition could ever be met.
  case conditionNotAllowed
  /// `builtin` is set on a role the engine does not define.
  case invalidBuiltinRole
  case malformedKey
  /// The same public key appears twice anywhere in the roster.
  case duplicateKey
  /// A `vault_nodes` entry is not the id of a `node` identity.
  case invalidVaultNode
  /// A role holding a console-only permission is bound to an identity other than a console.
  case consoleOnlyPermissionBoundRemotely
  /// A role holding a node-only permission is bound to an identity other than a node.
  case nodeOnlyPermissionBoundToNonNode
  /// A role holding a device-only permission is bound to an identity other than an `operator-device` or a
  /// `client-device`.
  case deviceOnlyPermissionBoundToNonDevice
  /// Under production trust, one identity holds both `node.route` and `node.model.serve`.
  case routeAndServeShared
  /// An identity named in `vault_nodes` holds `node.model.serve`.
  case vaultNodeServes
  /// A node has no `capacity_caps`, or its caps lack `memory_bytes` or `cpu_millis`.
  case missingCapacityCaps
  /// `capacity_caps` is on an identity other than a node, or a cap is beyond what any node can have.
  case invalidCapacityCaps
  /// A scheduling bound has `min` above `max`, allows more retries than the engine, or admits no valid pair
  /// of liveness timeouts.
  case invalidSchedulingBounds
  /// The `relay` record's id is not 32 lowercase hex digits or is the id of an identity in this roster or an earlier
  /// one of its chain, or its origins are not one to four distinct origins of the grammar in docs/spec/roster.md,
  /// "Relay"; or an identity has the id of the relay of this roster or an earlier one.
  case invalidRelay
  /// An identity's `relay` mark is empty, out of order or repeats a use, or has a use its kind may not have; or the
  /// roster has no `relay` record for it; or more identities carry a mark than ``RelayAdmission/maximumIdentities``.
  case invalidRelayUse
  /// No `vault_nodes` entry is an active identity, so no roster could follow this one.
  case noActiveVaultNode
  /// No `console` identity is active with a presence key, so no roster could follow this one.
  case noActiveConsole

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .notBasedOnCurrentRoster: "not_based_on_current_roster"
    case .signersNotAuthorized: "signers_not_authorized"
    case .trustModeMismatch: "trust_mode_mismatch"
    case .genesisNotAnchored: "genesis_not_anchored"
    case .anchorMismatch: "anchor_mismatch"
    case .anchorNotActive: "anchor_not_active"
    case .malformedBody: "malformed_body"
    case .duplicateMemberName: "duplicate_member_name"
    case .nonASCIIMemberName: "non_ascii_member_name"
    case .nonIntegerNumber: "non_integer_number"
    case .unknownField: "unknown_field"
    case .integerOutOfRange: "integer_out_of_range"
    case .headerMismatch: "header_mismatch"
    case .epochRegressed: "epoch_regressed"
    case .invalidGenesis: "invalid_genesis"
    case .versionNotIncreasing: "version_not_increasing"
    case .chainBroken: "chain_broken"
    case .issuedBeforePredecessor: "issued_before_predecessor"
    case .unsupportedMinimumSuite: "unsupported_minimum_suite"
    case .invalidEngineVersion: "invalid_engine_version"
    case .engineTooOld: "engine_too_old"
    case .invalidName: "invalid_name"
    case .duplicateName: "duplicate_name"
    case .reservedName: "reserved_name"
    case .unknownRole: "unknown_role"
    case .unknownTier: "unknown_tier"
    case .invalidPattern: "invalid_pattern"
    case .emptyScopeList: "empty_scope_list"
    case .invalidScope: "invalid_scope"
    case .scopeNotAllowed: "scope_not_allowed"
    case .conditionNotAllowed: "condition_not_allowed"
    case .invalidBuiltinRole: "invalid_builtin_role"
    case .malformedKey: "malformed_key"
    case .duplicateKey: "duplicate_key"
    case .invalidVaultNode: "invalid_vault_node"
    case .consoleOnlyPermissionBoundRemotely: "console_only_permission_bound_remotely"
    case .nodeOnlyPermissionBoundToNonNode: "node_only_permission_bound_to_non_node"
    case .deviceOnlyPermissionBoundToNonDevice: "device_only_permission_bound_to_non_device"
    case .routeAndServeShared: "route_and_serve_shared"
    case .vaultNodeServes: "vault_node_serves"
    case .missingCapacityCaps: "missing_capacity_caps"
    case .invalidCapacityCaps: "invalid_capacity_caps"
    case .invalidSchedulingBounds: "invalid_scheduling_bounds"
    case .invalidRelay: "invalid_relay"
    case .invalidRelayUse: "invalid_relay_use"
    case .noActiveVaultNode: "no_active_vault_node"
    case .noActiveConsole: "no_active_console"
    }
  }

  /// What the reason alone does not say, for the refusals that have more to say.
  public var detail: String? {
    guard case .engineTooOld(let minimum, let engine) = self else { return nil }
    return "the roster needs engine \(minimum) or later; this engine is \(engine)"
  }
}

/// Which signatures a verifier requires on a roster.
public enum RosterTrust: Sendable {
  /// The decided signers: the identity key of a vault node named in the current roster's `vault_nodes`, and
  /// the presence key of a `console` identity in the current roster. A first roster is accepted against the
  /// enrollment anchor instead.
  case production(genesisAnchor: GenesisAnchor?)
  /// **Insecure, development only.** Accepts rosters signed by the development signing key alone, and nothing
  /// else. Every roster accepted this way is marked ``VerifiedRoster/acceptedUnderDevelopmentKey``.
  case insecureDevelopment(developmentKey: CompositePublicKey)
}

/// What a node learns at enrollment, against which it accepts its first roster: the out-of-band trust that
/// starts a production chain (docs/spec/roster.md, "Genesis anchor"). Enrollment itself is not implemented
/// yet; callers construct the anchor from its result.
public struct GenesisAnchor: Sendable {
  public var vaultNode: String
  public var vaultNodeKey: CompositePublicKey
  public var console: String
  public var consolePresenceKey: CompositePublicKey

  public init(
    vaultNode: String, vaultNodeKey: CompositePublicKey, console: String,
    consolePresenceKey: CompositePublicKey
  ) {
    self.vaultNode = vaultNode
    self.vaultNodeKey = vaultNodeKey
    self.console = console
    self.consolePresenceKey = consolePresenceKey
  }
}

/// A roster that passed verification, usable as the ``SignerDirectory`` for the objects that follow. It
/// resolves roster identities only, never the development key or session certificates.
public struct VerifiedRoster: SignerDirectory {
  public let document: RosterDocument
  /// ``SignedObject/contentHash`` of the roster object; the next roster's `previous_hash`.
  public let contentHash: Data
  /// True when accepted under ``RosterTrust/insecureDevelopment(developmentKey:)``. Callers log it on every
  /// acceptance.
  public let acceptedUnderDevelopmentKey: Bool
  /// The signed object exactly as verified: what a node stores and relays, never a re-encoding.
  public let encoded: Data
  /// The signed header's issued-at, Unix seconds: the time its signers and liveness were judged at.
  public let issuedAt: Int64
  fileprivate let entries: [String: DirectoryEntry]
  /// The UTF-8 bytes of every identity id this roster or an earlier one of its chain lists: no relay may take one.
  fileprivate let listedIDs: Set<[UInt8]>
  /// The UTF-8 bytes of every relay id this roster or an earlier one of its chain names: no identity may take one.
  fileprivate let relayIDs: Set<[UInt8]>

  public var rosterVersion: UInt64 { document.version }
  public var rosterContentHash: Data { contentHash }

  public func entry(for reference: SignerReference) -> DirectoryEntry? {
    guard case .rosterKey(let id) = reference else { return nil }
    return entries[id]
  }

  fileprivate func kind(of id: String) -> IdentityKind? { document.identities.first { $0.id == id }?.kind }
}

/// A roster that passed every check but is not yet recorded against replay. Only the verifier that checked it
/// can commit it.
public struct CheckedRoster: Sendable {
  fileprivate let pending: VerifiedRoster
  fileprivate let checked: CheckedObject
  fileprivate let verifier: SignedObjectVerifier
  fileprivate let checkedBy: RosterVerifierInstance

  public var object: SignedObject { checked.object }
}

/// Identifies one roster verifier (and its copies), so a checked roster is committed under the trust it was
/// checked against.
private final class RosterVerifierInstance: Sendable {}

/// Verifies roster objects and their chain (docs/spec/signed-object.md, "Rosters"). The roster object is
/// recorded against replay only after every roster check has passed.
///
/// A roster is accepted for its place in the chain, never for its age: its expiry is not applied, and its
/// signers' standing and its liveness are judged at its own issued-at. How current a node's roster is, is
/// measured by roster checkpoints.
public struct RosterVerifier: Sendable {
  /// RFC 7493 §2.2: integers that every I-JSON implementation represents exactly.
  package static let maximumInteger: Int64 = (1 << 53) - 1
  /// The audience of roster and roster-checkpoint objects: every node in the fleet.
  public static let audience = "fleet"

  private let fleetID: UUID
  private let audiences: Set<String>
  private let trust: RosterTrust
  private let consoleOnlyPermissions: Set<String>
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let engineVersion: SemanticVersion
  private let instance = RosterVerifierInstance()

  /// - Parameter consoleOnlyPermissions: permissions that may only be bound to a console identity. Required
  ///   until the permission catalog lists the console permissions; there is deliberately no default.
  /// - Parameter engineVersion: the version a roster's minimum is compared with.
  public init(
    fleetID: UUID, audiences: Set<String>, trust: RosterTrust, consoleOnlyPermissions: Set<String>,
    clock: any VerifyingClock, replayStore: any ReplayStore, engineVersion: SemanticVersion = .engine
  ) {
    self.fleetID = fleetID
    self.audiences = audiences
    self.trust = trust
    self.consoleOnlyPermissions = consoleOnlyPermissions
    self.clock = clock
    self.replayStore = replayStore
    self.engineVersion = engineVersion
  }

  private var isDevelopment: Bool {
    if case .insecureDevelopment = trust { return true }
    return false
  }

  /// ``check(_:current:highestEpochSeen:)`` then commit, recording in the verifier's replay store.
  ///
  /// - Parameter highestEpochSeen: the highest epoch of any roster this node has accepted.
  public func verify(
    _ encoded: Data, current: VerifiedRoster?, highestEpochSeen: UInt64
  ) throws(RosterRejection) -> VerifiedRoster {
    let checked = try check(encoded, current: current, highestEpochSeen: highestEpochSeen)
    do {
      _ = try checked.verifier.commit(checked.checked)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// Every check of `encoded` as the successor of `current`, or as the first roster when `current` is nil,
  /// recording nothing.
  public func check(
    _ encoded: Data, current: VerifiedRoster?, highestEpochSeen: UInt64
  ) throws(RosterRejection) -> CheckedRoster {
    try check(
      encoded, current: current, highestEpochSeen: highestEpochSeen, replay: .notRecorded, time: .rosterChain)
  }

  /// Records a checked roster against replay through `insert`, inside the caller's transaction, so the record
  /// and the stored roster commit or roll back together. Package-internal for the reason
  /// ``SignedObjectVerifier/commit(_:recording:)`` is.
  package func commit(
    _ checked: CheckedRoster, recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(RosterRejection) -> VerifiedRoster {
    guard checked.checkedBy === instance else { throw .object(.checkedByAnotherVerifier) }
    do {
      _ = try checked.verifier.commit(checked.checked, recording: insert)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// Verifies a stored roster again, as the successor of `current`, when a node loads its chain: every check
  /// except the replay store and the times against the clock (docs/spec/roster.md, "Persistence and
  /// catch-up"). Package-internal, since it records nothing and asks no replay store.
  package func reverify(_ stored: Data, current: VerifiedRoster?) throws(RosterRejection) -> VerifiedRoster {
    try check(
      stored, current: current, highestEpochSeen: current?.document.epoch ?? 0, replay: .notConsulted,
      time: .stored
    ).pending
  }

  private func check(
    _ encoded: Data, current: VerifiedRoster?, highestEpochSeen: UInt64, replay: ReplayExpectation,
    time: TimeRule
  ) throws(RosterRejection) -> CheckedRoster {
    if let current, current.acceptedUnderDevelopmentKey != isDevelopment { throw .trustModeMismatch }
    let directory = try signerDirectory(current: current)
    let minimumSuite =
      current.map { SignatureSuite(rawValue: $0.document.minimumSuite) } ?? .compositeMLDSA65ECDSAP256
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(fleetID: fleetID, audiences: audiences, minimumSuite: minimumSuite),
      clock: clock,
      replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .roster, signers: directory, highestEpochSeen: highestEpochSeen,
        presenceMayBeAnotherSigner: true, replay: replay, time: time)
    } catch {
      throw .object(error)
    }

    let header = checked.object.header
    guard header.rosterVersion == current?.rosterVersion ?? 0 else { throw .notBasedOnCurrentRoster }
    try checkSigners(header, current: current)
    let document = try decode(checked.object.body)
    guard document.fleetID == header.fleetID, document.epoch == header.epoch else { throw .headerMismatch }
    if let current {
      guard document.epoch >= current.document.epoch else { throw .epochRegressed }
      guard document.version > current.document.version else { throw .versionNotIncreasing }
      guard document.previousHash == current.contentHash else { throw .chainBroken }
      // Signers' standing is judged at issued-at, so without this bound a signer's key could date a successor
      // to before its own expiry long after it.
      let (earliest, overflow) = current.issuedAt.subtractingReportingOverflow(
        SignedObjectVerifier.clockTolerance)
      guard overflow || header.issuedAt >= earliest else { throw .issuedBeforePredecessor }
    } else {
      guard document.version == 1, document.previousHash == nil else { throw .invalidGenesis }
      if case .production(let anchor?) = trust { try check(document, lists: anchor, at: header.issuedAt) }
    }
    // Every chain is verified from its first roster, so `current` carries the ids of all the rosters before it.
    let listedIDs = (current?.listedIDs ?? []).union(document.identities.map { Array($0.id.utf8) })
    let relayIDs = (current?.relayIDs ?? []).union(document.relay.map { [Array($0.id.utf8)] } ?? [])
    let entries = try validate(document, at: header.issuedAt, listedIDs: listedIDs, relayIDs: relayIDs)
    return CheckedRoster(
      pending: VerifiedRoster(
        document: document, contentHash: checked.object.contentHash,
        acceptedUnderDevelopmentKey: isDevelopment,
        encoded: encoded, issuedAt: header.issuedAt, entries: entries, listedIDs: listedIDs,
        relayIDs: relayIDs),
      checked: checked, verifier: verifier, checkedBy: instance)
  }

  /// Whether `rejection`, which ``check(_:current:highestEpochSeen:)`` returned for `encoded` after
  /// `current`, came after the object's signatures verified: a key `current` (or the fleet trust, for a
  /// genesis) names signed it. Anyone can send an object refused before that.
  public func refusalFollowsSignatures(
    _ rejection: RosterRejection, of encoded: Data, after current: VerifiedRoster?
  ) -> Bool {
    switch rejection {
    case .trustModeMismatch, .genesisNotAnchored:
      return false
    case .object(let reason):
      if let follows = reason.followsSignatures { return follows }
      guard let object = try? SignedObject(parsing: encoded),
        let directory = try? signerDirectory(current: current)
      else { return false }
      return SignedObjectVerifier.resolvesEverySigner(of: object, in: directory)
    default:
      return true
    }
  }

  // MARK: Signers

  private func signerDirectory(current: VerifiedRoster?) throws(RosterRejection) -> RosterSigners {
    var directory = RosterSigners(
      rosterVersion: current?.rosterVersion ?? 0, rosterContentHash: current?.contentHash ?? Data(),
      acceptedUnderDevelopmentKey: isDevelopment, entries: [:])
    for (id, entry) in current?.entries ?? [:] { directory.entries[.rosterKey(id)] = entry }
    switch trust {
    case .insecureDevelopment(let developmentKey):
      directory.entries[.developmentKey] = DirectoryEntry(
        identityKey: developmentKey, presenceKey: nil, isActive: true, expiresAt: nil)
    case .production(let anchor):
      guard current == nil else { break }
      guard let anchor else { throw .genesisNotAnchored }
      directory.entries[.rosterKey(anchor.vaultNode)] = DirectoryEntry(
        identityKey: anchor.vaultNodeKey, presenceKey: nil, isActive: true, expiresAt: nil)
      directory.entries[.rosterKey(anchor.console)] = DirectoryEntry(
        identityKey: nil, presenceKey: anchor.consolePresenceKey, isActive: true, expiresAt: nil)
    }
    return directory
  }

  /// The signatures are already verified and match the header's signer list; this checks whose they are.
  private func checkSigners(_ header: SignedObjectHeader, current: VerifiedRoster?) throws(RosterRejection) {
    switch trust {
    case .insecureDevelopment:
      guard header.signer == .developmentKey, header.presenceSigner == nil else {
        throw .signersNotAuthorized
      }
    case .production(let anchor):
      guard case .rosterKey(let vaultNode) = header.signer,
        case .rosterKey(let console) = header.presenceSigner
      else { throw .signersNotAuthorized }
      if let current {
        guard current.document.vaultNodes.contains(vaultNode), current.kind(of: console) == .console else {
          throw .signersNotAuthorized
        }
      } else {
        guard vaultNode == anchor?.vaultNode, console == anchor?.console else { throw .signersNotAuthorized }
      }
    }
  }

  private func check(
    _ document: RosterDocument, lists anchor: GenesisAnchor, at issuedAt: Int64
  ) throws(RosterRejection) {
    let vaultNode = document.identities.first { $0.id == anchor.vaultNode }
    let console = document.identities.first { $0.id == anchor.console }
    guard document.vaultNodes.contains(anchor.vaultNode), vaultNode?.kind == .node,
      vaultNode?.identityKey.publicKey == anchor.vaultNodeKey.rawRepresentation,
      console?.kind == .console,
      console?.presenceKey?.publicKey == anchor.consolePresenceKey.rawRepresentation
    else { throw .anchorMismatch }
    guard [vaultNode, console].allSatisfy({ $0?.isActive(at: issuedAt) == true }) else {
      throw .anchorNotActive
    }
  }

  // MARK: Body

  private func decode(_ body: Data) throws(RosterRejection) -> RosterDocument {
    let members: [StrictJSON.Member]?
    do {
      members = try StrictJSON.validate(body)
    } catch .duplicateMemberName {
      throw .duplicateMemberName
    } catch .nonASCIIMemberName {
      throw .nonASCIIMemberName
    } catch .nonIntegerNumber {
      throw .nonIntegerNumber
    } catch {
      throw .malformedBody
    }
    // Before the model is applied: a roster that needs a newer engine usually has members or values this one
    // does not know, and the version is what to report then.
    if let minimum = Self.minimumEngineVersion(among: members, of: body) {
      try Self.checkEngineVersion(minimum, engine: engineVersion)
    }
    let document: RosterDocument
    do {
      document = try StrictJSONBody.decoder().decode(RosterDocument.self, from: body)
    } catch {
      throw .malformedBody
    }
    // Codable ignores unknown keys; compare against what the model can represent.
    guard let original = try? JSONSerialization.jsonObject(with: body),
      let encoded = try? JSONEncoder().encode(document),
      let known = try? JSONSerialization.jsonObject(with: encoded),
      keys(of: original, areWithin: known)
    else { throw .unknownField }
    let caps = document.identities.compactMap(\.capacityCaps).flatMap { caps in
      [caps.memoryBytes, caps.cpuMillis, caps.gpus, caps.macosVMSlots]
    }
    let bounds = (document.scheduling?.singleBounds ?? []).flatMap { [$0.min, $0.max] }
    let backoff = document.scheduling?.retryBackoffSeconds.map { [$0.min, $0.max, $0.maxSteps] } ?? []
    let integers =
      [Int64(clamping: document.version), Int64(clamping: document.epoch)]
      + document.identities.flatMap { identity in [identity.expires] + identity.bindings.map(\.expires) }
      + caps + bounds.map(Optional.some) + backoff.map(Optional.some)
    let present = integers.compactMap { $0 }
    guard present.allSatisfy({ (0...Self.maximumInteger).contains($0) }) else { throw .integerOutOfRange }
    return document
  }

  /// Refuses a roster body whose `minimum_engine_version` is not a version or is above `engine`, read by itself as
  /// ``verify(_:current:highestEpochSeen:)`` reads it before the rest of the body: for enrollment, which reads a
  /// roster before it verifies the chain. A body with no minimum to read passes, for its decoding to refuse.
  package static func checkMinimumEngineVersion(
    of body: Data, engine: SemanticVersion
  ) throws(RosterRejection) {
    guard let minimum = minimumEngineVersion(among: try? StrictJSON.validate(body), of: body) else { return }
    try checkEngineVersion(minimum, engine: engine)
  }

  /// The body's `minimum_engine_version`, read by itself; nil when it is missing or no string, which decoding the
  /// whole body then refuses.
  private static func minimumEngineVersion(among members: [StrictJSON.Member]?, of body: Data) -> String? {
    let key = RosterDocument.CodingKeys.minimumEngineVersion.rawValue
    guard let member = members?.first(where: { $0.name.elementsEqual(key.utf8) }) else { return nil }
    let object = Data("{".utf8) + Data([UInt8](body)[member.span]) + Data("}".utf8)
    return (try? JSONDecoder().decode([String: String].self, from: object))?.values.first
  }

  /// Structural checks; returns the parsed keys by identity id.
  ///
  /// - Parameters:
  ///   - listedIDs: the identity ids of `document` and of every roster before it in the chain.
  ///   - relayIDs: the relay ids of `document` and of every roster before it in the chain.
  private func validate(
    _ document: RosterDocument, at issuedAt: Int64, listedIDs: Set<[UInt8]>, relayIDs: Set<[UInt8]>
  ) throws(RosterRejection) -> [String: DirectoryEntry] {
    guard SignatureSuite.supported.contains(SignatureSuite(rawValue: document.minimumSuite)) else {
      throw .unsupportedMinimumSuite
    }
    try checkNames(document.tiers.map(\.name), matchable: true)
    try checkNames(document.roles.map(\.name), matchable: true)
    try checkIdentityIDs(document.identities.map(\.id))
    try checkNames(document.releaseKeys.map(\.id))
    try checkNames(document.vaultNodes)
    let nodes = Set(document.identities.filter { $0.kind == .node }.map(\.id))
    guard document.vaultNodes.allSatisfy(nodes.contains) else { throw .invalidVaultNode }

    let tierNames = Set(document.tiers.map(\.name))
    var roles: [String: RosterRole] = [:]
    for role in document.roles {
      guard !role.builtin || RosterRole.builtinNames.contains(role.name) else { throw .invalidBuiltinRole }
      for grant in role.grants {
        guard Token.isValid(grant.permission), !grant.permission.contains("*") else { throw .invalidName }
        try check(grant.scope, tiers: tierNames)
        if let permission = Permission.named(grant.permission) {
          guard grant.scope.restricted.isSubset(of: permission.scopes) else { throw .scopeNotAllowed }
          guard permission.boundTo != .nodesOnly || grant.condition == .none else {
            throw .conditionNotAllowed
          }
        }
      }
      roles[role.name] = role
    }

    var keys = KeyRegistry()
    var entries: [String: DirectoryEntry] = [:]
    for identity in document.identities {
      guard Token.isValid(identity.owner), Token.isValid(identity.deviceClass),
        identity.labels.allSatisfy(isMatchable)
      else { throw .invalidName }
      try checkCaps(of: identity)
      for binding in identity.bindings {
        guard let role = roles[binding.role] else { throw .unknownRole }
        if let scope = binding.scope {
          try check(scope, tiers: tierNames)
          // A narrowing that no permission of the role can apply would silently narrow nothing.
          guard scope.restricted.isSubset(of: Self.dimensions(of: role)) else { throw .scopeNotAllowed }
        }
        if identity.kind != .console,
          role.grants.contains(where: { consoleOnlyPermissions.contains($0.permission) })
        {
          throw .consoleOnlyPermissionBoundRemotely
        }
        let classes = Self.bindingClasses(of: role)
        if classes.contains(.nodesOnly), !BindingClass.nodesOnly.allows(identity.kind) {
          throw .nodeOnlyPermissionBoundToNonNode
        }
        if classes.contains(.devicesOnly), !BindingClass.devicesOnly.allows(identity.kind) {
          throw .deviceOnlyPermissionBoundToNonDevice
        }
      }
      try checkServing(identity, roles: roles, isVaultNode: document.vaultNodes.contains(identity.id))
      if let uses = identity.relay {
        try check(
          uses, of: identity, isVaultNode: document.vaultNodes.contains(identity.id),
          hasRecord: document.relay != nil)
      }
      entries[identity.id] = DirectoryEntry(
        identityKey: try keys.register(identity.identityKey.publicKey),
        presenceKey: try identity.presenceKey.map { key throws(RosterRejection) in
          try keys.register(key.publicKey)
        },
        isActive: identity.status == .active, expiresAt: identity.expires)
    }
    // Every mark counts, whatever its identity's status or expiry, so a roster's projection at any time fits an
    // admission record, and whether the roster passes never depends on when it is checked.
    guard document.identities.count(where: { $0.relay != nil }) <= RelayAdmission.maximumIdentities else {
      throw .invalidRelayUse
    }
    for releaseKey in document.releaseKeys { _ = try keys.register(releaseKey.publicKey) }
    if let recoveryKey = document.recoveryKey { _ = try keys.register(recoveryKey.publicKey) }
    if let scheduling = document.scheduling { try check(scheduling) }
    if let relay = document.relay { try check(relay, listedIDs: listedIDs) }
    // The other way round: no identity takes an id the chain gave a relay, even once the relay is gone.
    guard !document.identities.contains(where: { relayIDs.contains(Array($0.id.utf8)) }) else {
      throw .invalidRelay
    }
    try checkLiveness(document, at: issuedAt)
    return entries
  }

  /// A gateway is an identity, and a process, of its own: it is never a vault node, and under production trust never
  /// the coordinator. Every binding counts, whatever its expiry, so whether a roster passes never depends on when it
  /// is checked.
  private func checkServing(
    _ identity: RosterIdentity, roles: [String: RosterRole], isVaultNode: Bool
  ) throws(RosterRejection) {
    let held = Set(identity.bindings.compactMap { roles[$0.role] }.flatMap(\.grants).map(\.permission))
    guard held.contains(Permission.nodeModelServe.name) else { return }
    guard !isVaultNode else { throw .vaultNodeServes }
    guard isDevelopment || !held.contains(Permission.nodeRoute.name) else { throw .routeAndServeShared }
  }

  private static func checkEngineVersion(_ text: String, engine: SemanticVersion) throws(RosterRejection) {
    guard Token.isValid(text), let minimum = SemanticVersion(text) else { throw .invalidEngineVersion }
    guard minimum <= engine else {
      throw .engineTooOld(minimum: text, engine: engine.description)
    }
  }

  /// Refuses a roster that no roster could follow: it must leave an active vault node and an active console
  /// with a presence key, the signers of the next roster, as of the roster's own issued-at.
  private func checkLiveness(_ document: RosterDocument, at issuedAt: Int64) throws(RosterRejection) {
    let active = document.identities.filter { $0.isActive(at: issuedAt) }
    guard active.contains(where: { document.vaultNodes.contains($0.id) }) else { throw .noActiveVaultNode }
    guard active.contains(where: { $0.kind == .console && $0.presenceKey != nil }) else {
      throw .noActiveConsole
    }
  }

  /// - Parameter matchable: the names are values scopes match against, so they may not contain `*`.
  private func checkNames(_ names: [String], matchable: Bool = false) throws(RosterRejection) {
    guard names.allSatisfy(matchable ? isMatchable : Token.isValid) else { throw .invalidName }
    guard Set(names).count == names.count else { throw .duplicateName }
  }

  private func checkIdentityIDs(_ ids: [String]) throws(RosterRejection) {
    guard ids.allSatisfy(RosterIdentity.isValidID) else { throw .invalidName }
    try checkNames(ids)
    guard RosterIdentity.reservedIDs.isDisjoint(with: ids) else { throw .reservedName }
  }

  private func isMatchable(_ name: String) -> Bool { Token.isValid(name) && !name.contains("*") }

  private func checkCaps(of identity: RosterIdentity) throws(RosterRejection) {
    guard identity.kind == .node else {
      guard identity.capacityCaps == nil else { throw .invalidCapacityCaps }
      return
    }
    guard let caps = identity.capacityCaps, caps.memoryBytes != nil, caps.cpuMillis != nil else {
      throw .missingCapacityCaps
    }
    guard (caps.gpus ?? 0) <= 1, (caps.macosVMSlots ?? 0) <= 2 else { throw .invalidCapacityCaps }
  }

  private func check(_ scheduling: SchedulingBounds) throws(RosterRejection) {
    let ranges =
      scheduling.singleBounds.map { ($0.min, $0.max) }
      + (scheduling.retryBackoffSeconds.map { [($0.min, $0.max)] } ?? [])
    guard ranges.allSatisfy({ $0.0 <= $0.1 }),
      (scheduling.retryBackoffSeconds?.maxSteps ?? 0) <= BackoffBound.maximumSteps
    else { throw .invalidSchedulingBounds }
    if let suspect = scheduling.nodeSuspectAfterSeconds, let lost = scheduling.nodeLostAfterSeconds,
      lost.max <= suspect.min
    {
      throw .invalidSchedulingBounds
    }
  }

  /// Each use at most once and in order, only the uses the identity's kind may have, and only beside the roster's
  /// own relay record: a mark left behind when the record is removed would be admitted again by any record added
  /// later, whatever its id.
  private func check(
    _ uses: [RelayUse], of identity: RosterIdentity, isVaultNode: Bool, hasRecord: Bool
  ) throws(RosterRejection) {
    guard hasRecord, !uses.isEmpty, uses == RelayUse.allCases.filter(uses.contains),
      uses.allSatisfy({ $0.isAllowed(on: identity.kind, isVaultNode: isVaultNode) })
    else { throw .invalidRelayUse }
  }

  /// The record's grammar, on its bytes, then its id against every identity's of the chain: an id names either a
  /// relay or an identity, never both, and never one after the other.
  private func check(_ relay: RosterRelay, listedIDs: Set<[UInt8]>) throws(RosterRejection) {
    let id = Array(relay.id.utf8)
    guard id.count == 32, id.allSatisfy(RelayGrammar.isLowercaseHexDigit),
      (1...4).contains(relay.origins.count), relay.origins.allSatisfy(RelayGrammar.isOrigin),
      RelayGrammar.areDistinct(relay.origins)
    else { throw .invalidRelay }
    guard !listedIDs.contains(id) else { throw .invalidRelay }
  }

  /// The binding classes of `role`'s cataloged permissions. A permission outside the catalog has none.
  private static func bindingClasses(of role: RosterRole) -> Set<BindingClass> {
    Set(role.grants.compactMap { Permission.named($0.permission)?.boundTo })
  }

  /// The dimensions a binding of `role` may narrow: those of its cataloged permissions. A permission outside
  /// the catalog has none, since no operation asks for it.
  private static func dimensions(of role: RosterRole) -> Set<ScopeDimension> {
    role.grants.reduce(into: []) { dimensions, grant in
      dimensions.formUnion(Permission.named(grant.permission)?.scopes ?? [])
    }
  }

  private func check(_ scope: GrantScope, tiers: Set<String>) throws(RosterRejection) {
    for list in scope.patternLists {
      guard let list else { continue }
      guard !list.isEmpty else { throw .emptyScopeList }
      guard list.allSatisfy(isPattern) else { throw .invalidPattern }
    }
    guard (scope.repos ?? []).allSatisfy(RepoName.isValidPattern) else { throw .invalidPattern }
    for tier in scope.tiers ?? [] where !tier.hasSuffix("*") {
      guard tiers.contains(tier) else { throw .unknownTier }
    }
    guard scope.own != false else { throw .invalidScope }
  }

  /// An exact value, or a prefix followed by one trailing `*`.
  private func isPattern(_ value: String) -> Bool {
    Token.isValid(value) && !value.dropLast().contains("*")
  }
}

/// The signers a roster object is checked against.
private struct RosterSigners: SignerDirectory {
  let rosterVersion: UInt64
  let rosterContentHash: Data
  let acceptedUnderDevelopmentKey: Bool
  var entries: [SignerReference: DirectoryEntry]

  func entry(for reference: SignerReference) -> DirectoryEntry? { entries[reference] }
}

/// The relay record's grammar (docs/spec/roster.md, "Relay"), on UTF-8 bytes: a string never decides it, so no
/// Unicode equivalence lets one origin pass under two spellings.
package enum RelayGrammar {
  private static let hyphen = UInt8(ascii: "-")

  /// Whether no two origins are the same bytes. Swift's `String` equality is canonical equivalence, which would
  /// call two different byte strings the same origin.
  package static func areDistinct(_ origins: [String]) -> Bool {
    Set(origins.map { Array($0.utf8) }).count == origins.count
  }

  /// `https://`, a host, and an optional `:` and port, with nothing after it.
  static func isOrigin(_ origin: String) -> Bool {
    let bytes = Array(origin.utf8)
    let scheme = Array("https://".utf8)
    guard bytes.starts(with: scheme) else { return false }
    let authority = bytes.dropFirst(scheme.count)
      .split(separator: UInt8(ascii: ":"), maxSplits: 1, omittingEmptySubsequences: false)
    return isHost(authority[0]) && (authority.count == 1 || isPort(authority[1]))
  }

  /// Two or more labels joined by `.`, at most 253 bytes. The last label starts with a letter, so no host reads as
  /// an IP address.
  private static func isHost(_ host: ArraySlice<UInt8>) -> Bool {
    let labels = host.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
    guard host.count <= 253, labels.count >= 2, labels.allSatisfy(isLabel), let last = labels.last?.first
    else {
      return false
    }
    return isLetter(last)
  }

  /// 1 to 63 of `a`–`z`, `0`–`9` and `-`, neither starting nor ending with `-`. An `xn--` label is only bytes.
  private static func isLabel(_ label: ArraySlice<UInt8>) -> Bool {
    (1...63).contains(label.count) && label.allSatisfy { isLetter($0) || isDigit($0) || $0 == hyphen }
      && label.first != hyphen && label.last != hyphen
  }

  /// Decimal 1 to 65535 with no leading zero, and never 443, so each origin has one spelling.
  private static func isPort(_ port: ArraySlice<UInt8>) -> Bool {
    guard (1...5).contains(port.count), port.allSatisfy(isDigit), port.first != UInt8(ascii: "0") else {
      return false
    }
    let value = port.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
    return value <= 65535 && value != 443
  }

  static func isLowercaseHexDigit(_ byte: UInt8) -> Bool {
    isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
  }

  private static func isLetter(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }
}

/// Parses every key once and refuses any key seen before.
private struct KeyRegistry {
  private var seen: Set<Data> = []

  mutating func register(_ raw: Data) throws(RosterRejection) -> CompositePublicKey {
    let key: CompositePublicKey
    do {
      key = try CompositePublicKey(rawRepresentation: raw)
    } catch {
      throw .malformedKey
    }
    guard seen.insert(raw).inserted else { throw .duplicateKey }
    return key
  }
}

extension RelayUse {
  /// `client` on the devices people hold, `route` and `serve` on a node that is not a vault node, and `push` on any
  /// node: a vault node signs push requests but never connects to a relay. None on a console or an agent. A `serve`
  /// holder need not hold `node.model.serve`: the coordinator checks that when it forwards. The enrollment authority
  /// applies the same rule to the marks a superseding grant carries.
  package func isAllowed(on kind: IdentityKind, isVaultNode: Bool) -> Bool {
    switch self {
    case .client: kind == .operatorDevice || kind == .clientDevice
    case .route, .serve: kind == .node && !isVaultNode
    case .push: kind == .node
    }
  }
}

/// Whether every object key in `value` also appears at the same place in `known`.
extension RosterIdentity {
  /// Active status and not past its expiry, if any, at `now` (Unix seconds).
  package func isActive(at now: Int64) -> Bool {
    status == .active && (expires.map { now <= $0 } ?? true)
  }
}

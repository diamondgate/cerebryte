import Foundation

/// The roster body: the fleet's identities, roles and grants, tiers, release keys and floors. It travels as
/// the I-JSON (RFC 7493) body of a signed object of type "roster"; see docs/spec/roster.md for the field
/// reference.
///
/// Verifiers check grants, never role names. Permission evaluation is not part of loading a roster.
public struct RosterDocument: Codable, Equatable, Sendable {
  public var fleetID: UUID
  /// Strictly increases with every change.
  public var version: UInt64
  /// Content hash of the roster this one replaces (``SignedObject/contentHash``); absent only at version 1.
  public var previousHash: Data?
  public var epoch: UInt64
  public var minimumEngineVersion: String
  public var minimumSuite: UInt16
  public var tiers: [RosterTier]
  public var roles: [RosterRole]
  public var identities: [RosterIdentity]
  /// Ids of the `node` identities whose identity key, with a console's presence key, signs the next roster.
  public var vaultNodes: [String]
  public var releaseKeys: [RosterReleaseKey]
  public var recoveryKey: RosterRecoveryKey?
  /// The range the console allows for each queue setting. Absent, or a setting absent from it: not tunable.
  public var scheduling: SchedulingBounds?
  /// The relay the fleet's identities may reach each other through. Absent: none.
  public var relay: RosterRelay?

  public init(
    fleetID: UUID, version: UInt64, previousHash: Data?, epoch: UInt64, minimumEngineVersion: String,
    minimumSuite: UInt16, tiers: [RosterTier], roles: [RosterRole], identities: [RosterIdentity],
    vaultNodes: [String], releaseKeys: [RosterReleaseKey], recoveryKey: RosterRecoveryKey?,
    scheduling: SchedulingBounds? = nil, relay: RosterRelay? = nil
  ) {
    self.fleetID = fleetID
    self.version = version
    self.previousHash = previousHash
    self.epoch = epoch
    self.minimumEngineVersion = minimumEngineVersion
    self.minimumSuite = minimumSuite
    self.tiers = tiers
    self.roles = roles
    self.identities = identities
    self.vaultNodes = vaultNodes
    self.releaseKeys = releaseKeys
    self.recoveryKey = recoveryKey
    self.scheduling = scheduling
    self.relay = relay
  }

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case version
    case previousHash = "previous_hash"
    case epoch
    case minimumEngineVersion = "minimum_engine_version"
    case minimumSuite = "minimum_suite"
    case tiers, roles, identities
    case vaultNodes = "vault_nodes"
    case releaseKeys = "release_keys"
    case recoveryKey = "recovery_key"
    case scheduling, relay
  }
}

/// The fleet's relay (docs/spec/roster.md, "Relay"). Its strings are checked as bytes when the roster is loaded.
public struct RosterRelay: Codable, Equatable, Sendable {
  /// 32 lowercase hex digits, and no id an identity of this roster or an earlier one of its chain has.
  public var id: String
  /// One to four distinct origins, each `https://` and a host, with an optional port other than 443.
  public var origins: [String]

  public init(id: String, origins: [String]) {
    self.id = id
    self.origins = origins
  }
}

/// The console's bounds on queue tuning (docs/spec/roster.md, "Scheduling bounds"). Fixed keys, so an unknown
/// setting is refused like any unknown field.
public struct SchedulingBounds: Codable, Equatable, Sendable {
  public var offerTimeoutSeconds: TuningBound?
  public var maximumClaimWaitSeconds: TuningBound?
  public var sweepIntervalSeconds: TuningBound?
  public var nodeSuspectAfterSeconds: TuningBound?
  public var nodeLostAfterSeconds: TuningBound?
  public var runtimeGraceSeconds: TuningBound?
  public var queuedLimit: TuningBound?
  public var liveAttemptLimit: TuningBound?
  public var waitingClaimsPerNode: TuningBound?
  public var unstartedOffersPerNode: TuningBound?
  public var abandonedOffersBeforeExclusion: TuningBound?
  public var retryBackoffSeconds: BackoffBound?

  public init(
    offerTimeoutSeconds: TuningBound? = nil, maximumClaimWaitSeconds: TuningBound? = nil,
    sweepIntervalSeconds: TuningBound? = nil, nodeSuspectAfterSeconds: TuningBound? = nil,
    nodeLostAfterSeconds: TuningBound? = nil, runtimeGraceSeconds: TuningBound? = nil,
    queuedLimit: TuningBound? = nil, liveAttemptLimit: TuningBound? = nil,
    waitingClaimsPerNode: TuningBound? = nil, unstartedOffersPerNode: TuningBound? = nil,
    abandonedOffersBeforeExclusion: TuningBound? = nil, retryBackoffSeconds: BackoffBound? = nil
  ) {
    self.offerTimeoutSeconds = offerTimeoutSeconds
    self.maximumClaimWaitSeconds = maximumClaimWaitSeconds
    self.sweepIntervalSeconds = sweepIntervalSeconds
    self.nodeSuspectAfterSeconds = nodeSuspectAfterSeconds
    self.nodeLostAfterSeconds = nodeLostAfterSeconds
    self.runtimeGraceSeconds = runtimeGraceSeconds
    self.queuedLimit = queuedLimit
    self.liveAttemptLimit = liveAttemptLimit
    self.waitingClaimsPerNode = waitingClaimsPerNode
    self.unstartedOffersPerNode = unstartedOffersPerNode
    self.abandonedOffersBeforeExclusion = abandonedOffersBeforeExclusion
    self.retryBackoffSeconds = retryBackoffSeconds
  }

  /// Every single-valued bound present, for the range checks.
  var singleBounds: [TuningBound] {
    [
      offerTimeoutSeconds, maximumClaimWaitSeconds, sweepIntervalSeconds, nodeSuspectAfterSeconds,
      nodeLostAfterSeconds, runtimeGraceSeconds, queuedLimit, liveAttemptLimit, waitingClaimsPerNode,
      unstartedOffersPerNode, abandonedOffersBeforeExclusion,
    ].compactMap { $0 }
  }

  enum CodingKeys: String, CodingKey {
    case offerTimeoutSeconds = "offer_timeout_seconds"
    case maximumClaimWaitSeconds = "maximum_claim_wait_seconds"
    case sweepIntervalSeconds = "sweep_interval_seconds"
    case nodeSuspectAfterSeconds = "node_suspect_after_seconds"
    case nodeLostAfterSeconds = "node_lost_after_seconds"
    case runtimeGraceSeconds = "runtime_grace_seconds"
    case queuedLimit = "queued_limit"
    case liveAttemptLimit = "live_attempt_limit"
    case waitingClaimsPerNode = "waiting_claims_per_node"
    case unstartedOffersPerNode = "unstarted_offers_per_node"
    case abandonedOffersBeforeExclusion = "abandoned_offers_before_exclusion"
    case retryBackoffSeconds = "retry_backoff_seconds"
  }
}

/// An inclusive range; `min == max` pins the setting.
public struct TuningBound: Codable, Equatable, Sendable {
  public var min: Int64
  public var max: Int64

  public init(min: Int64, max: Int64) {
    self.min = min
    self.max = max
  }
}

/// The range for each retry wait, and how many retries the tuning may list.
public struct BackoffBound: Codable, Equatable, Sendable {
  public var min: Int64
  public var max: Int64
  public var maxSteps: Int64

  /// The engine's own retry limit; no roster may allow more.
  static let maximumSteps: Int64 = 10

  public init(min: Int64, max: Int64, maxSteps: Int64) {
    self.min = min
    self.max = max
    self.maxSteps = maxSteps
  }

  enum CodingKeys: String, CodingKey {
    case min, max
    case maxSteps = "max_steps"
  }
}

/// An operator-named secret tier and the ceremony it requires.
public struct RosterTier: Codable, Equatable, Sendable {
  public var name: String
  public var ceremony: CeremonyLevel

  public init(name: String, ceremony: CeremonyLevel) {
    self.name = name
    self.ceremony = ceremony
  }
}

public enum CeremonyLevel: String, Codable, Sendable {
  case auto, touch, template, deploy
}

/// A named list of grants. Built-in roles are written out in full like any other.
public struct RosterRole: Codable, Equatable, Sendable {
  /// Names the engine defines; `builtin` may be set only on these (docs/permissions.md, "Roles").
  static let builtinNames: Set<String> = [
    "operator-admin", "operator-submit", "client", "agent", "worker", "coordinator", "model-gateway",
  ]

  public var name: String
  public var builtin: Bool
  public var grants: [Grant]

  public init(name: String, builtin: Bool, grants: [Grant]) {
    self.name = name
    self.builtin = builtin
    self.grants = grants
  }
}

/// One permission, the scope it applies to and the condition it needs. There are no deny rules.
public struct Grant: Codable, Equatable, Sendable {
  public var permission: String
  public var scope: GrantScope
  public var condition: GrantCondition

  public init(permission: String, scope: GrantScope, condition: GrantCondition) {
    self.permission = permission
    self.scope = scope
    self.condition = condition
  }
}

public enum GrantCondition: String, Codable, Sendable {
  case none, device, vault, console
}

/// Where a grant applies. An absent dimension is unrestricted. Each list holds exact values or prefix
/// patterns ending in a single `*`; there are no regular expressions.
public struct GrantScope: Codable, Equatable, Sendable {
  public var jobClasses: [String]?
  public var tiers: [String]?
  public var nodeLabels: [String]?
  public var repos: [String]?
  public var templates: [String]?
  public var endpoints: [String]?
  /// The model routes a grant covers, each a route name or a prefix of one followed by `*`.
  public var modelRoutes: [String]?
  /// When present, must be `true`: the grant covers only objects the requester submitted. There are no deny
  /// rules, so `false` would mean nothing and is refused.
  public var own: Bool?

  public init(
    jobClasses: [String]? = nil, tiers: [String]? = nil, nodeLabels: [String]? = nil, repos: [String]? = nil,
    templates: [String]? = nil, endpoints: [String]? = nil, modelRoutes: [String]? = nil, own: Bool? = nil
  ) {
    self.jobClasses = jobClasses
    self.tiers = tiers
    self.nodeLabels = nodeLabels
    self.repos = repos
    self.templates = templates
    self.endpoints = endpoints
    self.modelRoutes = modelRoutes
    self.own = own
  }

  var patternLists: [[String]?] { [jobClasses, tiers, nodeLabels, repos, templates, endpoints, modelRoutes] }

  /// The dimensions this scope restricts.
  var restricted: Set<ScopeDimension> {
    let lists: [(ScopeDimension, [String]?)] = [
      (.jobClasses, jobClasses), (.tiers, tiers), (.nodeLabels, nodeLabels), (.repos, repos),
      (.templates, templates), (.endpoints, endpoints), (.modelRoutes, modelRoutes),
    ]
    return Set(lists.filter { $0.1 != nil }.map(\.0) + (own == nil ? [] : [.own]))
  }

  enum CodingKeys: String, CodingKey {
    case jobClasses = "job_classes"
    case tiers
    case nodeLabels = "node_labels"
    case repos, templates, endpoints
    case modelRoutes = "model_routes"
    case own
  }
}

public struct RosterIdentity: Codable, Equatable, Sendable {
  public var id: String
  public var kind: IdentityKind
  public var owner: String
  public var identityKey: RosterPublicKey
  /// Touch ID-gated key for the `device` condition and console approvals.
  public var presenceKey: RosterPublicKey?
  public var deviceClass: String
  public var labels: [String]
  public var bindings: [RoleBinding]
  public var status: IdentityStatus
  /// Unix seconds; valid through this second.
  public var expires: Int64?
  /// Required on `node` identities, and allowed on no others.
  public var capacityCaps: CapacityCaps?
  /// What the identity may use the fleet's relay for. Absent: nothing.
  public var relay: [RelayUse]?

  public init(
    id: String, kind: IdentityKind, owner: String, identityKey: RosterPublicKey,
    presenceKey: RosterPublicKey?,
    deviceClass: String, labels: [String], bindings: [RoleBinding], status: IdentityStatus, expires: Int64?,
    capacityCaps: CapacityCaps? = nil, relay: [RelayUse]? = nil
  ) {
    self.id = id
    self.kind = kind
    self.owner = owner
    self.identityKey = identityKey
    self.presenceKey = presenceKey
    self.deviceClass = deviceClass
    self.labels = labels
    self.bindings = bindings
    self.status = status
    self.expires = expires
    self.capacityCaps = capacityCaps
    self.relay = relay
  }

  /// Ids no identity may have, since each already names something else: `development_key` is the signer the
  /// development-key acceptance log records for the development key itself, `development-key` the development key's
  /// seal recipient label, and `other` the node id that metrics give every node past their limit. Roster validation
  /// refuses them, and the enrollment authority refuses a grant for one, both as `reserved_name`.
  public static let reservedIDs: Set<String> = ["development_key", "development-key", "other"]

  /// Whether `id` is an identity id's grammar: a token with no `:`, which `<kind>:<id>` audiences such as
  /// `relay:<id>` keep for themselves. Other token fields keep the token grammar.
  public static func isValidID(_ id: String) -> Bool {
    Token.isValid(id) && !id.utf8.contains(UInt8(ascii: ":"))
  }

  enum CodingKeys: String, CodingKey {
    case id, kind, owner
    case identityKey = "identity_key"
    case presenceKey = "presence_key"
    case deviceClass = "device_class"
    case labels, bindings, status, expires
    case capacityCaps = "capacity_caps"
    case relay
  }
}

/// A use of the relay an identity's mark allows (docs/spec/roster.md, "Relay"). A mark lists each use at most
/// once, in the order of these cases.
public enum RelayUse: String, Codable, CaseIterable, Sendable {
  case client, route, push
  /// Answering model requests that arrive through the relay: the coordinator forwards a hello that came through the
  /// relay only to a responder marked so. Never in an admission record, since a gateway never signs in to a relay.
  case serve
}

/// The most of each resource the coordinator assumes a node has, whatever it reports. Memory and CPU are
/// required, and checked when the roster is loaded so that a missing one has its own reason; an absent GPU or
/// macOS VM slot cap leaves that dimension uncapped.
public struct CapacityCaps: Codable, Equatable, Sendable {
  public var memoryBytes: Int64?
  public var cpuMillis: Int64?
  public var gpus: Int64?
  public var macosVMSlots: Int64?

  public init(memoryBytes: Int64?, cpuMillis: Int64?, gpus: Int64? = nil, macosVMSlots: Int64? = nil) {
    self.memoryBytes = memoryBytes
    self.cpuMillis = cpuMillis
    self.gpus = gpus
    self.macosVMSlots = macosVMSlots
  }

  enum CodingKeys: String, CodingKey {
    case memoryBytes = "memory_bytes"
    case cpuMillis = "cpu_millis"
    case gpus
    case macosVMSlots = "macos_vm_slots"
  }
}

public enum IdentityKind: String, Codable, Sendable {
  case operatorDevice = "operator-device"
  case clientDevice = "client-device"
  case agent, node, console
}

public enum IdentityStatus: String, Codable, Sendable {
  case active, suspended, revoked
}

/// A composite public key (RFC 10073 encoding) and how each half is held: the visible protection record for
/// software-held keys.
public struct RosterPublicKey: Codable, Equatable, Sendable {
  public var publicKey: Data
  public var protection: KeyProtection

  public init(publicKey: Data, protection: KeyProtection) {
    self.publicKey = publicKey
    self.protection = protection
  }

  enum CodingKeys: String, CodingKey {
    case publicKey = "public_key"
    case protection
  }
}

public struct KeyProtection: Codable, Equatable, Sendable {
  public var mldsa: KeyStorage
  public var ecdsa: KeyStorage

  public init(mldsa: KeyStorage, ecdsa: KeyStorage) {
    self.mldsa = mldsa
    self.ecdsa = ecdsa
  }
}

public enum KeyStorage: String, Codable, Sendable {
  case hardware, software
}

/// Binds a role to an identity, optionally narrowed further and with its own expiry.
public struct RoleBinding: Codable, Equatable, Sendable {
  public var role: String
  public var scope: GrantScope?
  /// Unix seconds.
  public var expires: Int64?

  public init(role: String, scope: GrantScope?, expires: Int64?) {
    self.role = role
    self.scope = scope
    self.expires = expires
  }
}

public struct RosterReleaseKey: Codable, Equatable, Sendable {
  public var id: String
  public var publicKey: Data

  public init(id: String, publicKey: Data) {
    self.id = id
    self.publicKey = publicKey
  }

  enum CodingKeys: String, CodingKey {
    case id
    case publicKey = "public_key"
  }
}

public struct RosterRecoveryKey: Codable, Equatable, Sendable {
  public var publicKey: Data

  public init(publicKey: Data) { self.publicKey = publicKey }

  enum CodingKeys: String, CodingKey {
    case publicKey = "public_key"
  }
}

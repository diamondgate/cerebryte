import CerebryteCore
import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteStorage
import Foundation

/// A small fleet with throwaway keys: a vault node, a console, three worker nodes, an operator laptop, two
/// agents and a client device, under a roster verified the way a node verifies one. Every identity is bound to
/// the built-in role for its kind, and every node has capacity caps above ``defaultCapacity``. The laptop also
/// holds the `scheduler` role, to tune the queue and read its policy; the roster sets no scheduling bounds, so
/// nothing is tunable until a test adds them.
public struct Fleet: Sendable {
  public enum Trust: Sendable {
    /// Roster signed by the development key alone; every acceptance is marked as development.
    case development
    /// Roster signed by the vault node and the console's presence key, accepted against a genesis anchor.
    case production
  }

  public static let fleetID = UUID(
    uuid: (0x6F, 0x1D, 0x3C, 0x1E, 0x9A, 0x4B, 0x4C, 0x55, 0x8E, 0x2A, 0x3B, 0x7D, 0x9F, 0x0A, 0x1C, 0x24))
  public static let otherFleetID = UUID(
    uuid: (0x0B, 0x9E, 0x7A, 0x61, 0x2C, 0x3D, 0x4E, 0x5F, 0x8A, 0x9B, 0x0C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B))
  public static let start: Int64 = 1_800_000_000

  /// Identity ids by role in the tests.
  public static let vault = "vault-1"
  public static let console = "console-1"
  public static let mac = "mac-1"
  public static let otherMac = "mac-2"
  public static let linux = "linux-1"
  public static let laptop = "laptop"
  public static let agent = "agent-1"
  public static let otherAgent = "agent-2"
  public static let phone = "phone"

  public let trust: Trust
  public let clock: ManualClock
  public let developmentKey: SoftwareCompositeSigningKey
  public let consolePresenceKey: SoftwareCompositeSigningKey
  /// The laptop's presence key, for requests that need the `device` condition.
  public let laptopPresenceKey: SoftwareCompositeSigningKey
  private let keys: [String: SoftwareCompositeSigningKey]
  /// The genesis roster.
  public let roster: VerifiedRoster

  /// Where a fleet's keys come from.
  public enum Keys: Sendable {
    /// Keys generated once per process and shared by every fleet that asks for them. Key generation and the
    /// signatures on the genesis roster dominate a fleet's cost, and most tests only need the fleet's keys to
    /// agree with its roster. Two shared fleets of one trust are the same fleet.
    case shared
    /// Keys no other fleet holds, for a test that needs a fleet its subject has never seen.
    case fresh
    /// Keys fixed by `label`, so that what they hash to is the same in every run. Made for each fleet.
    case fixed(String)
  }

  /// What a fleet is built from: its keys and the genesis roster they sign.
  private struct Origin: Sendable {
    let developmentKey: SoftwareCompositeSigningKey
    let consolePresenceKey: SoftwareCompositeSigningKey
    let laptopPresenceKey: SoftwareCompositeSigningKey
    let keys: [String: SoftwareCompositeSigningKey]
    let roster: VerifiedRoster

    init(trust: Trust, clock: ManualClock, fixedBy label: String? = nil) throws {
      func newKey(_ name: String) throws -> SoftwareCompositeSigningKey {
        try label.map { try .fixed("\($0)/\(name)") } ?? SoftwareCompositeSigningKey()
      }
      developmentKey = try newKey("development")
      consolePresenceKey = try newKey("console-presence")
      laptopPresenceKey = try newKey("laptop-presence")
      var keys: [String: SoftwareCompositeSigningKey] = [:]
      for id in [
        Fleet.vault, Fleet.console, Fleet.mac, Fleet.otherMac, Fleet.linux, Fleet.laptop, Fleet.agent,
        Fleet.otherAgent, Fleet.phone,
      ] {
        keys[id] = try newKey(id)
      }
      self.keys = keys
      roster = try Fleet.verify(
        Fleet.genesisDocument(
          keys: keys, consolePresenceKey: consolePresenceKey, laptopPresenceKey: laptopPresenceKey),
        current: nil, trust: trust,
        clock: clock, developmentKey: developmentKey, keys: keys, consolePresenceKey: consolePresenceKey)
    }
  }

  private static let sharedDevelopment = Result { try Origin(trust: .development, clock: ManualClock(start)) }
  private static let sharedProduction = Result { try Origin(trust: .production, clock: ManualClock(start)) }

  public init(trust: Trust = .development, keys source: Keys = .shared) throws {
    self.trust = trust
    clock = ManualClock(Self.start)
    let origin: Origin
    switch (source, trust) {
    case (.fresh, _): origin = try Origin(trust: trust, clock: clock)
    case (.fixed(let label), _): origin = try Origin(trust: trust, clock: clock, fixedBy: label)
    case (.shared, .development): origin = try Self.sharedDevelopment.get()
    case (.shared, .production): origin = try Self.sharedProduction.get()
    }
    developmentKey = origin.developmentKey
    consolePresenceKey = origin.consolePresenceKey
    laptopPresenceKey = origin.laptopPresenceKey
    keys = origin.keys
    roster = origin.roster
  }

  /// What a node of this fleet trusts: the development key, or the genesis anchor.
  public var fleetTrust: FleetTrust {
    switch trust {
    case .development:
      FleetTrust(
        fleetID: Self.fleetID, rosters: .insecureDevelopment(developmentKey: developmentKey.publicKey))
    case .production:
      FleetTrust(
        fleetID: Self.fleetID,
        rosters: .production(
          genesisAnchor: GenesisAnchor(
            vaultNode: Self.vault, vaultNodeKey: key(Self.vault).publicKey, console: Self.console,
            consolePresenceKey: consolePresenceKey.publicKey)))
    }
  }

  /// Writes `fleet-trust.json` for this fleet into `directory`, as enrollment or `cerebryte-dev fleet init`
  /// would.
  public func writeTrustFile(in directory: String) throws {
    try FleetTrustFile.create(fleetTrust, in: directory)
  }

  /// A checkpoint of `roster`, signed as the vault would sign it: by the development key, or the vault node.
  public func checkpoint(
    of roster: VerifiedRoster, issuedAt: Int64? = nil, lifetime: Int64 = 300
  ) throws -> Data {
    let body = try encode(CheckpointBody(rosterHash: roster.contentHash))
    let signer: SignerReference = trust == .development ? .developmentKey : .rosterKey(Self.vault)
    let issued = issuedAt ?? clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .rosterCheckpoint,
      fleetID: Self.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued,
      expiresAt: issued + lifetime, epoch: roster.document.epoch, rosterVersion: roster.rosterVersion,
      signer: signer, audience: RosterVerifier.audience)
    let key = trust == .development ? developmentKey : key(Self.vault)
    return try SignedObject.sign(header: header, body: body, signers: [.identity(signer, key)]).encoded
  }

  /// The id of the relay ``relayRoster(after:marks:)`` names.
  public static let relayID = "5e4f3021120300ffeeddccbbaa998877"

  /// The roster after `current` naming the relay ``relayID``, with `marks` as identities' relay marks.
  public func relayRoster(
    after current: VerifiedRoster, marks: [String: [RelayUse]] = [Fleet.laptop: [.client]]
  ) throws -> VerifiedRoster {
    try successor(of: current) { document in
      document.relay = RosterRelay(id: Self.relayID, origins: ["https://relay.example.com"])
      for index in document.identities.indices {
        document.identities[index].relay = marks[document.identities[index].id]
      }
    }
  }

  /// A `relay-admission` of `roster` for its relay, signed as the vault would sign it: by the development key, or
  /// the vault node alone, or `signer` alone under production trust. Its body is the roster's projection at its
  /// issue time unless `body` is given, and its header names the roster's epoch unless `epoch` is given.
  public func relayAdmission(
    of roster: VerifiedRoster, issuedAt: Int64? = nil, lifetime: Int64 = 3600, body: Data? = nil,
    signer: String = Fleet.vault, epoch: UInt64? = nil
  ) throws -> Data {
    let issued = issuedAt ?? clock.unixSeconds
    let reference: SignerReference = trust == .development ? .developmentKey : .rosterKey(signer)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .relayAdmission,
      fleetID: Self.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued,
      expiresAt: issued + lifetime, epoch: epoch ?? roster.document.epoch,
      rosterVersion: roster.rosterVersion, signer: reference,
      audience: RelayAdmission.audience(relayID: roster.document.relay?.id ?? Self.relayID))
    let body = try body ?? encode(RelayAdmission.projection(of: roster.document, at: issued))
    let key = trust == .development ? developmentKey : key(signer)
    return try SignedObject.sign(header: header, body: body, signers: [.identity(reference, key)]).encoded
  }

  /// The holder a coordinator would have after loading the genesis roster.
  public func rosterHolder() -> RosterHolder {
    RosterHolder(
      fleet: fleetTrust, RosterHolder.Trust(roster: roster, highestEpochSeen: roster.document.epoch))
  }

  /// The next roster after `current`, with `change` applied.
  public func successor(
    of current: VerifiedRoster, _ change: (inout RosterDocument) -> Void
  ) throws -> VerifiedRoster {
    var next = current.document
    next.version += 1
    next.previousHash = current.contentHash
    change(&next)
    return try Self.verify(
      next, current: current, trust: trust, clock: clock, developmentKey: developmentKey, keys: keys,
      consolePresenceKey: consolePresenceKey)
  }

  public func key(_ id: String) -> SoftwareCompositeSigningKey { Self.key(id, in: keys) }

  private static func key(
    _ id: String, in keys: [String: SoftwareCompositeSigningKey]
  ) -> SoftwareCompositeSigningKey {
    guard let key = keys[id] else { preconditionFailure("no identity \(id) in the test fleet") }
    return key
  }

  // MARK: Signing

  /// Signs `body` as `type` by `signer` with the fleet's defaults, each overridable.
  ///
  /// - Parameter presenceKey: adds a presence signature by `signer` with this key.
  public func sign(
    _ type: ObjectType, body: Data, by signer: String, issuedAt: Int64? = nil, lifetime: Int64 = 60,
    audience: String? = nil, uniqueID: UUID = SignedObjectHeader.newUniqueID(), fleetID: UUID = Fleet.fleetID,
    epoch: UInt64 = 1, rosterVersion: UInt64 = 1, signingKey: SoftwareCompositeSigningKey? = nil,
    presenceKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try sign(
      type, body: body, signer: .rosterKey(signer), key: signingKey ?? key(signer), issuedAt: issuedAt,
      lifetime: lifetime, audience: audience, uniqueID: uniqueID, fleetID: fleetID, epoch: epoch,
      rosterVersion: rosterVersion, presenceKey: presenceKey)
  }

  /// Signs with the development key as the signer.
  public func signByDevelopmentKey(
    _ type: ObjectType, body: Data, audience: String? = nil, rosterVersion: UInt64 = 1
  ) throws -> Data {
    try sign(
      type, body: body, signer: .developmentKey, key: developmentKey, audience: audience,
      rosterVersion: rosterVersion)
  }

  private func sign(
    _ type: ObjectType, body: Data, signer: SignerReference, key: SoftwareCompositeSigningKey,
    issuedAt: Int64? = nil, lifetime: Int64 = 60, audience: String? = nil,
    uniqueID: UUID = SignedObjectHeader.newUniqueID(), fleetID: UUID = Fleet.fleetID, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1, presenceKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    let issued = issuedAt ?? clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + lifetime, epoch: epoch,
      rosterVersion: rosterVersion, signer: signer, presenceSigner: presenceKey.map { _ in signer },
      audience: audience ?? JobObjects.audience(for: type))
    let signers: [ObjectSigner] =
      [.identity(signer, key)] + (presenceKey.map { [.presence(signer, $0)] } ?? [])
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  // MARK: Requests

  public static let defaultSchedule = Schedule(
    jobClass: "build", resources: ResourceRequest(memoryBytes: 1 << 30), retrySafety: .idempotent,
    maxRuntimeSeconds: 600)

  /// A job spec whose payload is sealed to the standing prekeys of `recipients`.
  public func jobSpec(
    by signer: String = Fleet.laptop, schedule: Schedule = Fleet.defaultSchedule,
    payload: Data = Data("echo hello".utf8), sealedTo recipients: [String] = Fleet.nodes,
    lifetime: Int64 = 3600,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    let sealed = try sealed(payload, to: recipients, by: signer, uniqueID: uniqueID)
    return try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: sealed)), by: signer,
      lifetime: lifetime,
      uniqueID: uniqueID)
  }

  /// A job spec by `signer` that expires at `expiresAt`, an hour after it was issued, and asks for
  /// `maxRuntimeSeconds`. Its payload is no sealed box: it is for what reads only a spec's times and schedule, such as
  /// the client's pruning of the specs it recorded.
  public func unsealedJobSpec(
    expiringAt expiresAt: Int64, maxRuntimeSeconds: Int64 = 30, by signer: String = Fleet.laptop
  ) throws -> Data {
    var schedule = Self.defaultSchedule
    schedule.maxRuntimeSeconds = maxRuntimeSeconds
    return try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: Data([1]))), by: signer,
      issuedAt: expiresAt - 3600, lifetime: 3600)
  }

  public func cancel(
    _ jobID: String, by signer: String = Fleet.laptop, presenceKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try sign(
      .jobCancel, body: encode(CancelBody(jobID: jobID)), by: signer, lifetime: 300, presenceKey: presenceKey)
  }

  public func claim(by node: String = Fleet.mac, waitSeconds: Int64 = 0, issuedAt: Int64? = nil) throws
    -> Data
  {
    try sign(.jobClaim, body: encode(ClaimBody(waitSeconds: waitSeconds)), by: node, issuedAt: issuedAt)
  }

  public func start(_ jobID: String, attempt: Int64, by node: String = Fleet.mac) throws -> Data {
    try sign(.attemptStart, body: encode(AttemptReference(jobID: jobID, attempt: attempt)), by: node)
  }

  public static let defaultCapacity = Capacity(
    memoryBytes: 16 << 30, cpuMillis: 8000, gpus: 1, macosVMSlots: 2)

  /// Every node's caps in the genesis roster: above ``defaultCapacity`` in every dimension, so only a test
  /// that lowers them sees them.
  public static let defaultCaps = CapacityCaps(
    memoryBytes: 64 << 30, cpuMillis: 16_000, gpus: 1, macosVMSlots: 2)

  /// - Parameters:
  ///   - rosterVersion: the roster the node holds; a reply carries every roster after it.
  ///   - clock: the node's clock guard as the heartbeat reports it; by default `ok`, its mark the time the
  ///     heartbeat is signed at, which it says it was signed at the start of, and no exchange echoed.
  public func heartbeat(
    by node: String = Fleet.mac, capacity: Capacity = Fleet.defaultCapacity, running: [AttemptReference] = [],
    issuedAt: Int64? = nil, rosterVersion: UInt64 = 1, signingKey: SoftwareCompositeSigningKey? = nil,
    clock: HeartbeatClock? = nil
  ) throws -> Data {
    let issued = issuedAt ?? self.clock.unixSeconds
    let reported = clock ?? heartbeatClock(.ok, highWater: issued, at: issued)
    return try sign(
      .heartbeat, body: encode(HeartbeatBody(capacity: capacity, running: running, clock: reported)),
      by: node,
      issuedAt: issued, rosterVersion: rosterVersion, signingKey: signingKey)
  }

  /// A heartbeat's `clock`: the node's guard `state` and its mark, `highWater`, and the reset it applied, if any,
  /// for a heartbeat it signs at the start of the second `issuedAt`, now by the fleet's clock unless told otherwise.
  public func heartbeatClock(
    _ state: HeartbeatClockState, highWater: Int64, appliedReset: Data? = nil, at issuedAt: Int64? = nil
  ) -> HeartbeatClock {
    HeartbeatClock(
      state: state, highWater: highWater, appliedReset: appliedReset,
      sentAtMilliseconds: (issuedAt ?? clock.unixSeconds) * 1_000)
  }

  /// The run id of every report a test signs unless it names another: one run of the worker.
  public static let metricsRunID = String(repeating: "5a", count: 16)

  /// `node`'s `node-metrics` report: its totals since `startedAt`, collected now unless told otherwise.
  public func nodeMetrics(
    by node: String = Fleet.mac, runID: String = Fleet.metricsRunID, startedAt: Int64 = Fleet.start,
    sequence: Int64 = 1,
    collectedAt: Int64? = nil, samples: [NodeMetricSample] = [], issuedAt: Int64? = nil,
    rosterVersion: UInt64 = 1
  ) throws -> Data {
    try sign(
      .nodeMetrics,
      body: encode(
        NodeMetricsBody(
          runID: runID, startedAt: startedAt, sequence: sequence,
          collectedAt: collectedAt ?? clock.unixSeconds,
          samples: samples)),
      by: node, issuedAt: issuedAt, lifetime: 120, rosterVersion: rosterVersion)
  }

  public func result(
    _ jobID: String, attempt: Int64, outcome: Outcome, by node: String = Fleet.mac, exitCode: Int64? = nil,
    reason: String? = nil
  ) throws -> Data {
    try sign(
      .attemptResult,
      body: encode(
        ResultBody(jobID: jobID, attempt: attempt, outcome: outcome, exitCode: exitCode, reason: reason)),
      by: node,
      lifetime: 300)
  }

  /// A `scheduling-tuning` with `settings`, replacing the tuning whose content hash is `previous`. Signed by the
  /// laptop with its presence key unless told otherwise.
  public func tuning(
    _ settings: SchedulingSettings = SchedulingSettings(), previous: Data? = nil,
    by signer: String = Fleet.laptop,
    touched: Bool = true, presenceKey: SoftwareCompositeSigningKey? = nil, lifetime: Int64 = 300,
    uniqueID: UUID = SignedObjectHeader.newUniqueID(), rosterVersion: UInt64 = 1
  ) throws -> Data {
    try sign(
      .schedulingTuning, body: encode(SchedulingTuningBody(previousHash: previous, settings: settings)),
      by: signer,
      lifetime: lifetime, uniqueID: uniqueID, rosterVersion: rosterVersion,
      presenceKey: touched ? presenceKey ?? laptopPresenceKey : nil)
  }

  /// `node`'s `prekey` with `key`, addressed to the fleet.
  public func prekey(
    for node: String = Fleet.mac, key: PrekeyPrivateKey, issuedAt: Int64? = nil, lifetime: Int64 = 86_400,
    epoch: UInt64 = 1, rosterVersion: UInt64 = 1, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try sign(
      .prekey, body: encode(PrekeyBody(publicKey: key.publicKeyRepresentation)), by: node, issuedAt: issuedAt,
      lifetime: lifetime, audience: RosterVerifier.audience, uniqueID: uniqueID, epoch: epoch,
      rosterVersion: rosterVersion)
  }

  /// A `clock-reset` of `node`'s mark `replaces`, signed as a roster is: by the development key alone, or by the
  /// vault node with the console's presence key.
  public func clockReset(
    for node: String = Fleet.mac, replaces: Int64, reason: String = "clock corrected after running ahead",
    issuedAt: Int64? = nil, lifetime: Int64 = 300, epoch: UInt64 = 1, rosterVersion: UInt64 = 1
  ) throws -> Data {
    try clockReset(
      body: encode(ClockResetBody(nodeID: node, replacesHighWater: replaces, reason: reason)),
      issuedAt: issuedAt, lifetime: lifetime, epoch: epoch, rosterVersion: rosterVersion)
  }

  /// A `clock-reset` with `body` as its exact bytes, signed as ``clockReset(for:replaces:reason:issuedAt:lifetime:epoch:rosterVersion:)``.
  public func clockReset(
    body: Data, issuedAt: Int64? = nil, lifetime: Int64 = 300, epoch: UInt64 = 1, rosterVersion: UInt64 = 1
  ) throws -> Data {
    let issued = issuedAt ?? clock.unixSeconds
    let development = trust == .development
    let signer: SignerReference = development ? .developmentKey : .rosterKey(Self.vault)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .clockReset,
      fleetID: Self.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued,
      expiresAt: issued + lifetime, epoch: epoch, rosterVersion: rosterVersion, signer: signer,
      presenceSigner: development ? nil : .rosterKey(Self.console), audience: RosterVerifier.audience)
    let signers: [ObjectSigner] =
      development
      ? [.identity(.developmentKey, developmentKey)]
      : [.identity(signer, key(Self.vault)), .presence(.rosterKey(Self.console), consolePresenceKey)]
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  /// Bounds for every setting that hold every default, so a test may tune any setting.
  public static let schedulingBounds = SchedulingBounds(
    offerTimeoutSeconds: TuningBound(min: 30, max: 300),
    maximumClaimWaitSeconds: TuningBound(min: 5, max: 60),
    sweepIntervalSeconds: TuningBound(min: 1, max: 30),
    nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300),
    nodeLostAfterSeconds: TuningBound(min: 120, max: 900),
    runtimeGraceSeconds: TuningBound(min: 60, max: 3_600),
    queuedLimit: TuningBound(min: 1, max: 100), liveAttemptLimit: TuningBound(min: 1, max: 8),
    waitingClaimsPerNode: TuningBound(min: 1, max: 2), unstartedOffersPerNode: TuningBound(min: 1, max: 8),
    abandonedOffersBeforeExclusion: TuningBound(min: 1, max: 5),
    retryBackoffSeconds: BackoffBound(min: 10, max: 3_600, maxSteps: 3))

  public func encode(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }

  // MARK: Roster

  /// The built-in roles as the fleet's roster writes them out.
  public static let roles: [RosterRole] = {
    func grant(_ permission: String, _ scope: GrantScope = GrantScope()) -> Grant {
      Grant(permission: permission, scope: scope, condition: .none)
    }
    let own = GrantScope(own: true)
    let submitter = [
      grant("jobs.submit"), grant("jobs.status.read", own), grant("jobs.cancel", own), grant("roster.read"),
    ]
    return [
      RosterRole(
        name: "worker", builtin: true,
        grants: [
          grant("node.jobs.run"), grant("node.heartbeat"), grant("node.results.report"), grant("roster.read"),
        ]),
      RosterRole(name: "coordinator", builtin: true, grants: [grant("node.route"), grant("roster.read")]),
      RosterRole(name: "operator-submit", builtin: true, grants: submitter),
      RosterRole(name: "agent", builtin: true, grants: submitter),
      RosterRole(name: "client", builtin: true, grants: submitter),
      // The floor of `schedule.tuning.write` needs presence whatever the grant's condition.
      RosterRole(
        name: "scheduler", builtin: false,
        grants: [grant("schedule.tuning.write"), grant("policy.read"), grant("metrics.read")]),
    ]
  }()

  private static func genesisDocument(
    keys: [String: SoftwareCompositeSigningKey], consolePresenceKey: SoftwareCompositeSigningKey,
    laptopPresenceKey: SoftwareCompositeSigningKey
  ) -> RosterDocument {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func key(_ signingKey: SoftwareCompositeSigningKey) -> RosterPublicKey {
      RosterPublicKey(publicKey: signingKey.publicKey.rawRepresentation, protection: hardware)
    }
    func identity(
      _ id: String, _ kind: IdentityKind, labels: [String] = [], presence: SoftwareCompositeSigningKey? = nil,
      roles: [String] = []
    ) -> RosterIdentity {
      RosterIdentity(
        id: id, kind: kind, owner: "operator", identityKey: key(Self.key(id, in: keys)),
        presenceKey: presence.map(key),
        deviceClass: "mac", labels: labels,
        bindings: roles.map { RoleBinding(role: $0, scope: nil, expires: nil) }, status: .active,
        expires: nil, capacityCaps: kind == .node ? defaultCaps : nil)
    }
    return RosterDocument(
      fleetID: fleetID, version: 1, previousHash: nil, epoch: 1,
      minimumEngineVersion: CerebryteVersion.current,
      minimumSuite: 1,
      tiers: [RosterTier(name: "routine", ceremony: .auto)], roles: roles,
      identities: [
        identity(vault, .node, labels: ["apple-silicon"], roles: ["worker"]),
        identity(console, .console, presence: consolePresenceKey),
        identity(mac, .node, labels: ["apple-silicon", "macos"], roles: ["worker"]),
        identity(otherMac, .node, labels: ["apple-silicon", "macos"], roles: ["worker"]),
        identity(linux, .node, labels: ["linux"], roles: ["worker"]),
        identity(
          laptop, .operatorDevice, presence: laptopPresenceKey, roles: ["operator-submit", "scheduler"]),
        identity(agent, .agent, roles: ["agent"]),
        identity(otherAgent, .agent, roles: ["agent"]),
        identity(phone, .clientDevice, roles: ["client"]),
      ],
      vaultNodes: [vault], releaseKeys: [], recoveryKey: nil)
  }

  private static func verify(
    _ document: RosterDocument, current: VerifiedRoster?, trust: Trust, clock: ManualClock,
    developmentKey: SoftwareCompositeSigningKey, keys: [String: SoftwareCompositeSigningKey],
    consolePresenceKey: SoftwareCompositeSigningKey
  ) throws -> VerifiedRoster {
    let body = try JSONEncoder().encode(document)
    let issued = clock.unixSeconds
    func header(signer: SignerReference, presence: SignerReference?) -> SignedObjectHeader {
      SignedObjectHeader(
        protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster, fleetID: fleetID,
        uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 3600,
        epoch: document.epoch, rosterVersion: current?.rosterVersion ?? 0, signer: signer,
        presenceSigner: presence, audience: "fleet")
    }
    let verifierTrust: RosterTrust
    let encoded: Data
    switch trust {
    case .development:
      verifierTrust = .insecureDevelopment(developmentKey: developmentKey.publicKey)
      encoded = try SignedObject.sign(
        header: header(signer: .developmentKey, presence: nil), body: body,
        signers: [.identity(.developmentKey, developmentKey)]
      ).encoded
    case .production:
      let vaultKey = key(vault, in: keys)
      verifierTrust = .production(
        genesisAnchor: GenesisAnchor(
          vaultNode: vault, vaultNodeKey: vaultKey.publicKey, console: console,
          consolePresenceKey: consolePresenceKey.publicKey))
      encoded = try SignedObject.sign(
        header: header(signer: .rosterKey(vault), presence: .rosterKey(console)), body: body,
        signers: [.identity(.rosterKey(vault), vaultKey), .presence(.rosterKey(console), consolePresenceKey)]
      ).encoded
    }
    let verifier = RosterVerifier(
      fleetID: fleetID, audiences: ["fleet"], trust: verifierTrust, consoleOnlyPermissions: ["roster.change"],
      clock: clock, replayStore: InMemoryReplayStore())
    return try verifier.verify(encoded, current: current, highestEpochSeen: current?.document.epoch ?? 0)
  }
}

import CerebryteProtocol
import CerebryteQueue
import Foundation

/// A small fleet with throwaway keys: a vault node, a console, three worker nodes, an operator laptop, two
/// agents and a client device, under a roster verified the way a node verifies one.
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
  private let keys: [String: SoftwareCompositeSigningKey]
  /// The genesis roster.
  public let roster: VerifiedRoster

  public init(trust: Trust = .development) throws {
    self.trust = trust
    clock = ManualClock(Self.start)
    developmentKey = try SoftwareCompositeSigningKey()
    consolePresenceKey = try SoftwareCompositeSigningKey()
    var keys: [String: SoftwareCompositeSigningKey] = [:]
    for id in [
      Self.vault, Self.console, Self.mac, Self.otherMac, Self.linux, Self.laptop, Self.agent, Self.otherAgent,
      Self.phone,
    ] {
      keys[id] = try SoftwareCompositeSigningKey()
    }
    self.keys = keys
    roster = try Self.verify(
      Self.genesisDocument(keys: keys, consolePresenceKey: consolePresenceKey), current: nil, trust: trust,
      clock: clock, developmentKey: developmentKey, keys: keys, consolePresenceKey: consolePresenceKey)
  }

  /// The holder a coordinator would have after loading the genesis roster.
  public func rosterHolder() -> RosterHolder {
    RosterHolder(RosterHolder.Trust(roster: roster, highestEpochSeen: roster.document.epoch))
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
  public func sign(
    _ type: ObjectType, body: Data, by signer: String, issuedAt: Int64? = nil, lifetime: Int64 = 60,
    audience: String? = nil, uniqueID: UUID = SignedObjectHeader.newUniqueID(), fleetID: UUID = Fleet.fleetID,
    epoch: UInt64 = 1, rosterVersion: UInt64 = 1, signingKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try sign(
      type, body: body, signer: .rosterKey(signer), key: signingKey ?? key(signer), issuedAt: issuedAt,
      lifetime: lifetime, audience: audience, uniqueID: uniqueID, fleetID: fleetID, epoch: epoch,
      rosterVersion: rosterVersion)
  }

  /// Signs with the development key as the signer.
  public func signByDevelopmentKey(_ type: ObjectType, body: Data) throws -> Data {
    try sign(type, body: body, signer: .developmentKey, key: developmentKey)
  }

  private func sign(
    _ type: ObjectType, body: Data, signer: SignerReference, key: SoftwareCompositeSigningKey,
    issuedAt: Int64? = nil, lifetime: Int64 = 60, audience: String? = nil,
    uniqueID: UUID = SignedObjectHeader.newUniqueID(), fleetID: UUID = Fleet.fleetID, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1
  ) throws -> Data {
    let issued = issuedAt ?? clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + lifetime, epoch: epoch,
      rosterVersion: rosterVersion, signer: signer, presenceSigner: nil,
      audience: audience ?? QueuePolicy.audience(for: type))
    return try SignedObject.sign(header: header, body: body, signers: [.identity(signer, key)]).encoded
  }

  // MARK: Requests

  public static let defaultSchedule = Schedule(
    jobClass: "build", resources: ResourceRequest(memoryBytes: 1 << 30), retrySafety: .idempotent,
    maxRuntimeSeconds: 600)

  public func jobSpec(
    by signer: String = Fleet.laptop, schedule: Schedule = Fleet.defaultSchedule,
    payload: Data = Data("echo hello".utf8), lifetime: Int64 = 3600,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: payload)), by: signer,
      lifetime: lifetime,
      uniqueID: uniqueID)
  }

  public func cancel(_ jobID: String, by signer: String = Fleet.laptop) throws -> Data {
    try sign(.jobCancel, body: encode(CancelBody(jobID: jobID)), by: signer, lifetime: 300)
  }

  public func claim(by node: String = Fleet.mac, waitSeconds: Int64 = 0) throws -> Data {
    try sign(.jobClaim, body: encode(ClaimBody(waitSeconds: waitSeconds)), by: node)
  }

  public func start(_ jobID: String, attempt: Int64, by node: String = Fleet.mac) throws -> Data {
    try sign(.attemptStart, body: encode(AttemptReference(jobID: jobID, attempt: attempt)), by: node)
  }

  public static let defaultCapacity = Capacity(
    memoryBytes: 16 << 30, cpuMillis: 8000, gpus: 1, macosVMSlots: 2)

  public func heartbeat(
    by node: String = Fleet.mac, capacity: Capacity = Fleet.defaultCapacity, running: [AttemptReference] = [],
    issuedAt: Int64? = nil
  ) throws -> Data {
    try sign(
      .heartbeat, body: encode(HeartbeatBody(capacity: capacity, running: running)), by: node,
      issuedAt: issuedAt)
  }

  public func result(
    _ jobID: String, attempt: Int64, outcome: Outcome, by node: String = Fleet.mac, exitCode: Int64? = nil
  ) throws -> Data {
    try sign(
      .attemptResult,
      body: encode(ResultBody(jobID: jobID, attempt: attempt, outcome: outcome, exitCode: exitCode)),
      by: node,
      lifetime: 300)
  }

  public func encode(_ value: some Encodable) throws -> Data { try JSONEncoder().encode(value) }

  // MARK: Roster

  private static func genesisDocument(
    keys: [String: SoftwareCompositeSigningKey], consolePresenceKey: SoftwareCompositeSigningKey
  ) -> RosterDocument {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func key(_ signingKey: SoftwareCompositeSigningKey) -> RosterPublicKey {
      RosterPublicKey(publicKey: signingKey.publicKey.rawRepresentation, protection: hardware)
    }
    func identity(
      _ id: String, _ kind: IdentityKind, labels: [String] = [], presence: SoftwareCompositeSigningKey? = nil
    ) -> RosterIdentity {
      RosterIdentity(
        id: id, kind: kind, owner: "operator", identityKey: key(Self.key(id, in: keys)),
        presenceKey: presence.map(key),
        deviceClass: "mac", labels: labels, bindings: [], status: .active, expires: nil)
    }
    return RosterDocument(
      fleetID: fleetID, version: 1, previousHash: nil, epoch: 1, minimumEngineVersion: "0.1.0",
      minimumSuite: 1,
      tiers: [RosterTier(name: "routine", ceremony: .auto)], roles: [],
      identities: [
        identity(vault, .node, labels: ["apple-silicon"]),
        identity(console, .console, presence: consolePresenceKey),
        identity(mac, .node, labels: ["apple-silicon", "macos"]),
        identity(otherMac, .node, labels: ["apple-silicon", "macos"]),
        identity(linux, .node, labels: ["linux"]),
        identity(laptop, .operatorDevice),
        identity(agent, .agent),
        identity(otherAgent, .agent),
        identity(phone, .clientDevice),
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

import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** Worker nodes in a development fleet, and a development submitter whose key
/// lives in the fleet directory to sign diagnostic jobs and their cancels by hand.
extension DevelopmentFleet {
  static let submitterID = "operator-1"
  static let submitterKeyFileName = "operator-1-key"
  static let submitterKeyFile = TaggedKeyFile<SoftwareCompositeSigningKey>(
    tag: Data("cerebryte-development-submitter-key-v1\n".utf8))
  static let jobLifetime: Int64 = 3600
  static let cancelLifetime: Int64 = 300

  /// What `fleet add-node` wrote, by path; `submitterKey` only when this run created it.
  struct AddedNode: Equatable {
    let document: String
    let submitterKey: String?
    let trust: String
  }

  /// Writes the next roster document after the newest signed roster in `fleetDirectory`, adding `nodeID` with
  /// `publicKey` as a node bound to the built-in worker role, with `labels` and `caps`; adds the development
  /// submitter, bound to the built-in submit role for diagnostic jobs only, if the roster does not list it yet,
  /// creating its key; and writes the fleet's trust file into the worker's state directory. Refuses, before
  /// writing anything, if any of those files exists, either directory is not owner-only, or the roster already
  /// lists the id or the key; takes back what it wrote if a later step fails.
  static func addNode(
    fleetDirectory: String, nodeID: String, publicKey: Data, labels: [String], caps: CapacityCaps,
    workerStateDirectory: String
  ) throws -> AddedNode {
    try OwnerOnlyPath.checkDirectory(fleetDirectory)
    try OwnerOnlyPath.checkDirectory(workerStateDirectory)
    guard Token.isValid(nodeID) else { throw DevelopmentFleetError.invalidNodeID(nodeID) }
    guard (try? CompositePublicKey(rawRepresentation: publicKey)) != nil else {
      throw DevelopmentFleetError.invalidPublicKey
    }
    let developmentKey = try loadKey(fleetDirectory: fleetDirectory)
    let latest = try latestRoster(in: fleetDirectory)
    // The checks read `current`, never the `next` being built: Swift 6.3's mandatory optimiser crashes on
    // closures that capture a local var which is mutated around them.
    let current = latest.document
    guard !current.identities.contains(where: { $0.id == nodeID }) else {
      throw DevelopmentFleetError.identityExists(nodeID)
    }
    guard !current.identities.contains(where: { $0.identityKey.publicKey == publicKey }) else {
      throw DevelopmentFleetError.keyListed
    }
    let document = "\(fleetDirectory)/roster-\(current.version + 1).json"
    let submitterKey = "\(fleetDirectory)/\(submitterKeyFileName)"
    let trust = FleetTrustFile.path(in: workerStateDirectory)
    let submitter = current.identities.first { $0.id == submitterID }
    for path in [document, trust] + (submitter == nil ? [submitterKey] : []) where try exists(path) {
      throw DevelopmentFleetError.exists(path)
    }
    let roleNames = Set(current.roles.map(\.name))
    var next = current
    next.version += 1
    next.previousHash = latest.contentHash
    next.roles += Self.builtinRoles.filter { !roleNames.contains($0.name) }
    next.identities.append(
      RosterIdentity(
        id: nodeID, kind: .node, owner: "operator", identityKey: softwareKey(publicKey), presenceKey: nil,
        deviceClass: "mac", labels: labels, bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
        status: .active, expires: nil, capacityCaps: caps))
    // Everything this run writes, taken back if a later step fails, so the run can simply be repeated.
    var written: [String] = []
    do {
      if submitter == nil {
        let key = try submitterKeyFile.create(at: submitterKey)
        written.append(submitterKey)
        next.identities.append(developmentSubmitter(key.publicKey))
      }
      try writeNew(try encoded(next), to: document)
      written.append(document)
      try FleetTrustFile.create(
        FleetTrust(
          fleetID: next.fleetID, rosters: .insecureDevelopment(developmentKey: developmentKey.publicKey)),
        in: workerStateDirectory)
    } catch {
      for path in written.reversed() { unlink(path) }
      throw error
    }
    return AddedNode(document: document, submitterKey: submitter == nil ? submitterKey : nil, trust: trust)
  }

  /// A diagnostic job: it waits `runSeconds`, then reports `exitCode`.
  struct DiagnosticJob {
    var runSeconds: Int64
    var exitCode: Int64
    var maxRuntimeSeconds: Int64 = 60
    var memoryBytes: Int64 = 1 << 30
    var retrySafety: RetrySafety = .idempotent
  }

  /// Signs a cancel of `jobID` as the development submitter, under the newest signed roster in `fleetDirectory`.
  static func signCancel(fleetDirectory: String, jobID: String, at now: Int64) throws -> Data {
    guard Data(lowercaseHex: jobID, count: 32) != nil else { throw DevelopmentFleetError.invalidJobID(jobID) }
    return try signAsSubmitter(
      .jobCancel, body: try JSONEncoder().encode(CancelBody(jobID: jobID)), lifetime: cancelLifetime,
      fleetDirectory: fleetDirectory, at: now)
  }

  static func signAsSubmitter(
    _ type: ObjectType, body: Data, lifetime: Int64, fleetDirectory: String, at now: Int64,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    let (key, roster) = try listedSubmitter(in: fleetDirectory)
    let signer = SignerReference.rosterKey(submitterID)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: roster.fleetID,
      uniqueID: uniqueID, issuedAt: now, expiresAt: now + lifetime, epoch: roster.epoch,
      rosterVersion: roster.version, signer: signer, audience: JobObjects.audience(for: type))
    return try SignedObject.sign(header: header, body: body, signers: [.identity(signer, key)]).encoded
  }

  /// The development submitter's key and the newest signed roster, which must list it with that key: every worker
  /// would refuse what the roster does not let this key sign.
  static func listedSubmitter(
    in fleetDirectory: String
  ) throws -> (key: SoftwareCompositeSigningKey, roster: RosterDocument) {
    let key = try loadSubmitterKey(at: "\(fleetDirectory)/\(submitterKeyFileName)")
    let roster = try latestRoster(in: fleetDirectory).document
    guard let listed = roster.identities.first(where: { $0.id == submitterID }) else {
      throw DevelopmentFleetError.submitterNotListed(rosterVersion: roster.version)
    }
    guard listed.identityKey.publicKey == key.publicKey.rawRepresentation else {
      throw DevelopmentFleetError.submitterKeyNotListed(rosterVersion: roster.version)
    }
    return (key, roster)
  }

  /// The development submitter's key. One return per branch, not a `let` assigned in a `do` with a pattern
  /// `catch`: Swift 6.3's mandatory optimiser crashes on that shape.
  private static func loadSubmitterKey(at path: String) throws -> SoftwareCompositeSigningKey {
    do {
      return try submitterKeyFile.load(at: path)
    } catch {
      if case .io(errno: ENOENT) = error { throw DevelopmentFleetError.noSubmitterKey(path) }
      throw error
    }
  }

  /// The newest signed roster in `fleetDirectory`: the `roster-<version>.cbo` with the highest version.
  static func latestRoster(in fleetDirectory: String) throws -> (
    document: RosterDocument, contentHash: Data
  ) {
    let versions = try FileManager.default.contentsOfDirectory(atPath: fleetDirectory).compactMap { name in
      name.wholeMatch(of: /roster-([1-9][0-9]*)\.cbo/).flatMap { UInt64($0.1) }
    }
    guard let version = versions.max() else { throw DevelopmentFleetError.noRoster(fleetDirectory) }
    let path = "\(fleetDirectory)/roster-\(version).cbo"
    let signed = try SignedObject(parsing: try Data(contentsOf: URL(fileURLWithPath: path)))
    let document = try StrictJSONBody.decode(RosterDocument.self, from: signed.body)
    guard document.version == version else { throw DevelopmentFleetError.misnamedRoster(path) }
    return (document, signed.contentHash)
  }

  /// The built-in roles a worker node and the development submitter are bound to, written out in full.
  private static let builtinRoles: [RosterRole] = {
    func grant(_ permission: String, _ scope: GrantScope = GrantScope()) -> Grant {
      Grant(permission: permission, scope: scope, condition: .none)
    }
    return [
      RosterRole(
        name: "worker", builtin: true,
        grants: [
          grant("node.jobs.run"), grant("node.heartbeat"), grant("node.results.report"), grant("roster.read"),
        ]),
      RosterRole(
        name: "operator-submit", builtin: true,
        grants: [
          grant("jobs.submit"), grant("jobs.status.read", GrantScope(own: true)),
          grant("jobs.cancel", GrantScope(own: true)), grant("roster.read"),
        ]),
    ]
  }()

  /// The development submitter: an operator device that may submit, read and cancel its own diagnostic jobs.
  private static func developmentSubmitter(_ key: CompositePublicKey) -> RosterIdentity {
    RosterIdentity(
      id: submitterID, kind: .operatorDevice, owner: "operator",
      identityKey: softwareKey(key.rawRepresentation),
      presenceKey: nil, deviceClass: "mac", labels: [],
      bindings: [
        RoleBinding(
          role: "operator-submit", scope: GrantScope(jobClasses: [DiagnosticTask.jobClass]), expires: nil)
      ],
      status: .active, expires: nil)
  }

  private static func softwareKey(_ publicKey: Data) -> RosterPublicKey {
    RosterPublicKey(publicKey: publicKey, protection: KeyProtection(mldsa: .software, ecdsa: .software))
  }
}

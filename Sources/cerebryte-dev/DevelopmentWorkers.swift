import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** The built-in roles of a development fleet, and a development submitter whose key
/// lives in the fleet directory to sign diagnostic jobs and their cancels by hand.
extension DevelopmentFleet {
  static let submitterID = "operator-1"
  static let submitterKeyFileName = "operator-1-key"
  static let submitterKeyFile = TaggedKeyFile<SoftwareCompositeSigningKey>(
    tag: Data("cerebryte-development-submitter-key-v1\n".utf8))
  static let jobLifetime: Int64 = 3600
  static let cancelLifetime: Int64 = 300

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
  /// `catch`: Swift 6.3's mandatory optimizer crashes on that shape.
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

  /// The built-in roles a worker node, the coordinator and the development submitter are bound to, written out in
  /// full.
  static let builtinRoles: [RosterRole] = {
    func grant(_ permission: String, _ scope: GrantScope = GrantScope()) -> Grant {
      Grant(permission: permission, scope: scope, condition: .none)
    }
    return [
      RosterRole(
        name: "worker", builtin: true,
        grants: [
          grant("node.jobs.run"), grant("node.heartbeat"), grant("node.results.report"), grant("roster.read"),
        ]),
      RosterRole(name: "coordinator", builtin: true, grants: [grant("node.route"), grant("roster.read")]),
      RosterRole(
        name: "operator-submit", builtin: true,
        grants: [
          grant("jobs.submit"), grant("jobs.status.read", GrantScope(own: true)),
          grant("jobs.cancel", GrantScope(own: true)), grant("roster.read"), grant("policy.read"),
        ]),
    ]
  }()

  /// The development submitter: an operator device that may submit, read and cancel its own diagnostic jobs, and read
  /// the scheduling policy.
  static func developmentSubmitter(_ key: CompositePublicKey) -> RosterIdentity {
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

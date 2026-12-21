import CerebryteProtocol
import CerebryteStorage
import Foundation

/// **Insecure, development only.** The built-in roles of a development fleet, and the newest roster it signed.
extension DevelopmentFleet {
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

  /// The built-in roles a worker node, the coordinator and an operator device are bound to, written out in full.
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
          grant("metrics.read"),
        ]),
    ]
  }()
}

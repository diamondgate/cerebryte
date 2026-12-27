import CerebryteProtocol
import Foundation

/// **Insecure, development only.** Suspending, revoking and reactivating an identity: a roster change the
/// development key signs, in place of editing a roster document by hand.
extension DevelopmentFleet {
  /// What `fleet set-status` wrote, by path, to publish in this order.
  struct StatusChange: Equatable {
    let document: String
    let roster: String
    let checkpoint: String
    /// The relay admission record of the new roster, when it names a relay: adopting the roster drops the record a
    /// holder had, so the vault signs one with every roster.
    let relayAdmission: String?
    let rosterVersion: UInt64
  }

  /// Writes, signs and checkpoints the roster after the newest signed one in `fleetDirectory`, with the status of
  /// `id` set to `status`: `roster-<version>.json`, `roster-<version>.cbo` and `checkpoint-<version>.cbo`, and, when the
  /// roster names a relay, its relay admission record at `now`, `relay-admission-<version>-<now>.cbo`. Refuses an
  /// id the roster does not list, a status it has already, and any change to a revoked identity: revocation is
  /// final, and a new key comes with a new id. Refuses, before writing anything, if any of the files exists; takes
  /// back what it wrote if a later step fails.
  static func setStatus(
    fleetDirectory: String, id: String, status: IdentityStatus, at now: Int64
  ) throws -> StatusChange {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      let key = try loadKey(fleetDirectory: fleetDirectory)
      let latest = try latestRoster(in: fleetDirectory)
      var next = latest.document
      guard let index = next.identities.firstIndex(where: { $0.id == id }) else {
        throw DevelopmentFleetError.identityNotListed(id)
      }
      let current = next.identities[index].status
      guard current != .revoked else { throw DevelopmentFleetError.identityRevoked(id) }
      guard current != status else { throw DevelopmentFleetError.statusUnchanged(id, status.rawValue) }
      next.identities[index].status = status
      next.version += 1
      next.previousHash = latest.contentHash
      let change = StatusChange(
        document: "\(fleetDirectory)/roster-\(next.version).json",
        roster: "\(fleetDirectory)/roster-\(next.version).cbo",
        checkpoint: "\(fleetDirectory)/checkpoint-\(next.version).cbo",
        relayAdmission: next.relay.map { _ in
          relayAdmissionPath(fleetDirectory: fleetDirectory, rosterVersion: next.version, issuedAt: now)
        }, rosterVersion: next.version)
      for path in [change.document, change.roster, change.checkpoint]
        + [change.relayAdmission].compactMap({ $0 })
      where try exists(path) {
        throw DevelopmentFleetError.exists(path)
      }
      let previous = try Data(
        contentsOf: URL(fileURLWithPath: "\(fleetDirectory)/roster-\(latest.document.version).cbo"))
      let document = try encoded(next)
      let signed = try signRoster(document, previous: previous, key: key, at: now)
      let checkpoint = try signCheckpoint(of: signed, key: key, at: now)
      let admission = try change.relayAdmission.map { path in
        (try signRelayAdmission(of: next, key: key, at: now), path)
      }
      var written: [String] = []
      do {
        for (contents, path) in [
          (document, change.document), (signed, change.roster), (checkpoint, change.checkpoint),
        ] + [admission].compactMap({ $0 }) {
          try writeNew(contents, to: path)
          written.append(path)
        }
      } catch {
        for path in written.reversed() { unlink(path) }
        throw error
      }
      return change
    }
  }
}

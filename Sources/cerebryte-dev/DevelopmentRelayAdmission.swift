import CerebryteProtocol
import Foundation

/// **Insecure, development only.** Relay admission records (docs/spec/relay.md, "Admission"), signed by the
/// development key as the vault signs them in production.
extension DevelopmentFleet {
  /// A record `relay admission sign` wrote: where, and its bytes exactly as written, the only bytes ever sent.
  struct SignedRelayAdmission: Equatable {
    let path: String
    let object: Data
    let rosterVersion: UInt64
    /// How many identities it admits.
    let identities: Int
    let lifetime: Int64
  }

  /// Signs a relay admission record of the signed roster at `rosterPath`, or of the newest in `fleetDirectory`, issued
  /// at `now` and valid for `lifetime` seconds, into `output`, or by default into
  /// ``relayAdmissionPath(fleetDirectory:rosterVersion:issuedAt:)``.
  /// The roster must verify under the fleet's development trust, as a node verifies it: as the successor of the
  /// roster before it in `fleetDirectory`, every one of them signed by the development key. Holds the enrollment lock,
  /// as every command that reads the newest roster does. Never replaces a file. A record written to `output` is
  /// written to the default file too, which refuses every other record of this roster and second, wherever it goes:
  /// a second record of them is `admission_conflict`.
  static func signRelayAdmissionFile(
    fleetDirectory: String, roster rosterPath: String?, output: String?, lifetime: Int64, at now: Int64
  ) throws -> SignedRelayAdmission {
    try withEnrollmentLock(fleetDirectory: fleetDirectory) {
      let key = try loadKey(fleetDirectory: fleetDirectory)
      let roster = try developmentRoster(at: rosterPath, in: fleetDirectory, key: key).document
      let object = try signRelayAdmission(of: roster, key: key, lifetime: lifetime, at: now)
      let ownPath = relayAdmissionPath(
        fleetDirectory: fleetDirectory, rosterVersion: roster.version, issuedAt: now)
      // A record of this roster signed this second already, wherever it went, makes this one admission_conflict.
      guard try !exists(ownPath) else { throw DevelopmentFleetError.relayAdmissionSignedThisSecond(ownPath) }
      try writeNew(object, to: ownPath)
      let path = output ?? ownPath
      if path != ownPath {
        do {
          try writeNew(object, to: path)
        } catch {
          unlink(ownPath)
          throw error
        }
      }
      return SignedRelayAdmission(
        path: path, object: object, rosterVersion: roster.version,
        identities: RelayAdmission.projection(of: roster, at: now).identities.count, lifetime: lifetime)
    }
  }

  /// The signed roster at `path`, or the newest in `fleetDirectory`, verified under development trust from `key`:
  /// the fleet directory's chain from version 1, then the roster at `path` as the successor of the one it replaces.
  /// A roster signed otherwise, a production roster among them, is refused.
  private static func developmentRoster(
    at path: String?, in fleetDirectory: String, key: SoftwareCompositeSigningKey
  ) throws -> VerifiedRoster {
    let chain: [VerifiedRoster]
    do {
      chain = try verifiedChain(in: fleetDirectory, key: key)
    } catch let rejection as RosterRejection {
      throw DevelopmentFleetError.notADevelopmentRoster(fleetDirectory, reason: rejection.reason)
    }
    guard let path else {
      guard let newest = chain.last else { throw DevelopmentFleetError.noRoster(fleetDirectory) }
      return newest
    }
    let signed = try Data(contentsOf: URL(fileURLWithPath: path))
    do {
      // A roster's header names the version it replaces: 0 for version 1. One replacing a version the chain does
      // not hold is checked against the newest, and refused as not based on it.
      let replaces = try SignedObject(parsing: signed).header.rosterVersion
      let previous = replaces == 0 ? nil : chain.first { $0.rosterVersion == replaces } ?? chain.last
      return try FleetTrust(
        fleetID: chain[0].document.fleetID, rosters: .insecureDevelopment(developmentKey: key.publicKey)
      ).rosterVerifier(clock: UnguardedSystemClock(), replayStore: InMemoryReplayStore())
        .reverify(signed, current: previous)
    } catch let rejection as SignedObjectRejection {
      throw DevelopmentFleetError.notADevelopmentRoster(path, reason: rejection.rawValue)
    } catch let rejection as RosterRejection {
      throw DevelopmentFleetError.notADevelopmentRoster(path, reason: rejection.reason)
    }
  }
}

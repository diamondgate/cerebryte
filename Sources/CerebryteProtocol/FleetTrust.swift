import Foundation

/// What a node trusts for its roster chain, from outside the chain: its fleet, and either the genesis anchor
/// it learned at enrollment or, insecurely, the development key. It holds public keys only.
public struct FleetTrust: Sendable {
  public let fleetID: UUID
  public let rosters: RosterTrust

  public init(fleetID: UUID, rosters: RosterTrust) {
    self.fleetID = fleetID
    self.rosters = rosters
  }

  /// Rosters for this fleet, addressed to `fleet`, with the catalog's console-only permissions.
  public func rosterVerifier(
    clock: any VerifyingClock, replayStore: any ReplayStore, engineVersion: SemanticVersion = .engine
  ) -> RosterVerifier {
    RosterVerifier(
      fleetID: fleetID, audiences: [RosterVerifier.audience], trust: rosters,
      consoleOnlyPermissions: Permission.consoleOnly, clock: clock, replayStore: replayStore,
      engineVersion: engineVersion)
  }

  public func checkpointVerifier(clock: any VerifyingClock, replayStore: any ReplayStore)
    -> RosterCheckpointVerifier
  {
    RosterCheckpointVerifier(fleetID: fleetID, trust: rosters, clock: clock, replayStore: replayStore)
  }
}

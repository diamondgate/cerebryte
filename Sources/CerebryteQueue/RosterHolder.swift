import CerebryteProtocol
import Synchronization

/// The roster the coordinator checks signed requests against, and the highest roster epoch it has seen,
/// under the fleet trust it accepts rosters against. Empty until a roster is loaded or published; every signed
/// request is then refused as `roster_unavailable`.
public final class RosterHolder: Sendable {
  public struct Trust: Sendable {
    public let roster: VerifiedRoster
    /// Raised only from vault-signed rosters, never from other objects.
    public let highestEpochSeen: UInt64

    public init(roster: VerifiedRoster, highestEpochSeen: UInt64) {
      self.roster = roster
      self.highestEpochSeen = highestEpochSeen
    }
  }

  /// The fleet and genesis trust from `fleet-trust.json`, which every roster chain starts from.
  public let fleet: FleetTrust
  private let trust: Mutex<Trust?>

  public init(fleet: FleetTrust, _ trust: Trust? = nil) {
    self.fleet = fleet
    self.trust = Mutex(trust)
  }

  public var current: Trust? { trust.withLock { $0 } }

  /// Takes a newer roster. The caller verified it as the successor of the current one. In the coordinator only
  /// the queue's actor calls this, so within one of its turns that does not suspend the roster cannot change.
  public func replace(with newer: Trust) { trust.withLock { $0 = newer } }
}

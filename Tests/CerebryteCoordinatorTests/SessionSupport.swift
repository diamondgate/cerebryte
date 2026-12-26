import CerebryteCoordinator
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging

/// The test fleet with a coordinator identity: roster version 2 binds ``coordinatorID``, a node, to the built-in
/// `coordinator` role in place of `worker`, and marks the laptop `client` beside the fleet's `relay` record, which
/// every mark needs, so its hellos may come through a relay. The laptop, an operator device, opens sessions.
struct SessionScene: Sendable {
  static let coordinatorID = Fleet.otherMac
  static let relayID = "0123456789abcdef0123456789abcdef"

  let fleet: Fleet
  let roster: RosterHolder

  /// The genesis roster's successor that binds ``coordinatorID`` to the coordinator role alone, gives the fleet a
  /// relay, and marks the laptop `client`.
  static func routing(_ fleet: Fleet) throws -> VerifiedRoster {
    try fleet.successor(of: fleet.roster) { document in
      for index in document.identities.indices where document.identities[index].id == Self.coordinatorID {
        document.identities[index].bindings = [RoleBinding(role: "coordinator", scope: nil, expires: nil)]
      }
      for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
        document.identities[index].relay = [.client]
      }
      document.relay = RosterRelay(id: Self.relayID, origins: ["https://relay.example.com"])
    }
  }

  init() throws {
    fleet = try Fleet()
    let routing = try Self.routing(fleet)
    roster = RosterHolder(
      fleet: fleet.fleetTrust, RosterHolder.Trust(roster: routing, highestEpochSeen: routing.document.epoch))
  }

  var clock: ManualClock { fleet.clock }

  /// The coordinator's identity, as its key signs.
  var identity: SessionIdentity {
    SessionIdentity(id: Self.coordinatorID, key: fleet.key(Self.coordinatorID))
  }

  var current: RosterHolder.Trust {
    get throws {
      guard let current = roster.current else { throw SessionSceneError.noRoster }
      return current
    }
  }

  /// A handshake by `id` toward the coordinator, under the current roster.
  func initiator(as id: String = Fleet.laptop) throws -> SessionInitiator {
    let trust = try current
    return try SessionInitiator(
      identity: SessionIdentity(id: id, key: fleet.key(id)), responder: Self.coordinatorID,
      roster: trust.roster,
      highestEpochSeen: trust.highestEpochSeen, clock: clock)
  }

  /// Holds the successor of the current roster with `change` applied, as an adoption would.
  func adopt(_ change: (inout RosterDocument) -> Void) throws {
    let next = try fleet.successor(of: try current.roster, change)
    roster.replace(with: RosterHolder.Trust(roster: next, highestEpochSeen: next.document.epoch))
  }

  /// Sets `id`'s status in a new roster.
  func set(_ id: String, to status: IdentityStatus) throws {
    try adopt { document in
      for index in document.identities.indices where document.identities[index].id == id {
        document.identities[index].status = status
      }
    }
  }
}

enum SessionSceneError: Error {
  case noRoster
  case unexpected(String)
}

extension CapturedLog {
  /// The metadata of each line logged as `message`, in order.
  func lines(_ message: String) -> [Logger.Metadata] {
    all.filter { $0.1 == message }.map(\.2)
  }

  /// The `reason` of each `session_closed` line, in order.
  var closeReasons: [String] { lines("session_closed").compactMap { $0["reason"]?.description } }
}

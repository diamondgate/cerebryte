import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

/// The coordinator's own identity: the node id its enrollment pinned in the queue database, with the public key of
/// the key it made (docs/spec/enrollment.md, "The coordinator"). Pinned once; nothing replaces it.
public struct CoordinatorIdentity: Equatable, Sendable {
  public let nodeID: String
  /// RFC 10073 encoding.
  public let publicKey: Data
  /// The enrollment request that pinned it.
  public let requestID: UUID
  /// Unix seconds.
  public let pinnedAt: Int64
}

/// How the queue's current roster lists the coordinator's identity: as `current`, or by why it does not.
public enum CoordinatorStanding: String, Equatable, Sendable {
  /// Listed, active and unexpired, under the key.
  case current
  /// No roster is held yet.
  case rosterUnavailable = "roster_unavailable"
  case notListed = "identity_not_listed"
  /// Suspended, revoked or expired.
  case notActive = "identity_not_active"
  /// Listed under another key.
  case keyMismatch = "identity_key_mismatch"
}

extension CoordinatorStanding {
  /// How `roster` lists the identity `nodeID` under `publicKey` (RFC 10073 encoding) at `now`, in Unix seconds: the
  /// roster alone decides, so whoever holds it needs no turn of the queue.
  public init(of nodeID: String, publicKey: Data, in roster: VerifiedRoster?, at now: Int64) {
    guard let roster else {
      self = .rosterUnavailable
      return
    }
    guard let entry = roster.entry(for: .rosterKey(nodeID)) else {
      self = .notListed
      return
    }
    // An identity's expiry is the last second it is valid.
    guard entry.isActive, entry.expiresAt.map({ now <= $0 }) ?? true else {
      self = .notActive
      return
    }
    self = entry.identityKey?.rawRepresentation == publicKey ? .current : .keyMismatch
  }
}

/// What pinning the coordinator's identity came to.
public enum CoordinatorPinning: Equatable, Sendable {
  case pinned(CoordinatorIdentity)
  /// Nothing was pinned: the current roster does not list the identity as current.
  case notCurrent(CoordinatorStanding)
}

extension JobQueue {
  /// The fleet trust the queue was opened under, which every roster it holds verifies from.
  public nonisolated var fleetTrust: FleetTrust { gate.roster.fleet }

  /// The roster signed requests are checked against now; nil until the first is loaded or published. A session's
  /// hello is checked against it too.
  public nonisolated var heldRoster: RosterHolder.Trust? { gate.roster.current }

  /// Where signed requests are recorded against replay, in the coordinator database, so a restart keeps every
  /// record. A session's hello is recorded there too.
  public nonisolated var replayStore: any ReplayStore { gate.replayStore }

  /// The identity the coordinator enrolled as; nil until its enrollment pinned one.
  public func coordinatorIdentity() throws(QueueRejection) -> CoordinatorIdentity? {
    try read { try $0.coordinatorIdentity() }
  }

  /// How the current roster lists `identity`.
  public func coordinatorStanding(of identity: CoordinatorIdentity) -> CoordinatorStanding {
    standing(of: identity.nodeID, publicKey: identity.publicKey)
  }

  /// Pins the identity the coordinator's enrollment adopted, only while the current roster lists it as current: one
  /// suspended or revoked since the adoption is not pinned. The check and the pin are one turn of the queue, which no
  /// roster adopted can come between. The same identity again is answered as pinned, so a step a restart repeats
  /// finds it done; any other is refused `conflicting_resubmission`.
  public func pinCoordinatorIdentity(
    nodeID: String, publicKey: CompositePublicKey, requestID: UUID
  ) throws(QueueRejection) -> CoordinatorPinning {
    let pinning = CoordinatorIdentity(
      nodeID: nodeID, publicKey: publicKey.rawRepresentation, requestID: requestID, pinnedAt: now)
    let standing = standing(of: nodeID, publicKey: pinning.publicKey)
    return try write { connection in
      if let held = try connection.coordinatorIdentity() {
        guard held.nodeID == nodeID, held.publicKey == pinning.publicKey, held.requestID == requestID else {
          throw QueueRejection.conflictingResubmission
        }
        return .pinned(held)
      }
      guard standing == .current else { return .notCurrent(standing) }
      try connection.run(
        """
        INSERT INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at)
        VALUES (1, ?1, ?2, ?3, ?4)
        """, .text(nodeID), .blob(pinning.publicKey), .blob(requestID.bytes), .integer(pinning.pinnedAt))
      return .pinned(pinning)
    }
  }

  private func standing(of nodeID: String, publicKey: Data) -> CoordinatorStanding {
    CoordinatorStanding(of: nodeID, publicKey: publicKey, in: gate.roster.current?.roster, at: now)
  }
}

extension Connection {
  fileprivate func coordinatorIdentity() throws -> CoordinatorIdentity? {
    try row("SELECT node_id, public_key, request_id, pinned_at FROM coordinator_identity WHERE slot = 1") {
      row in
      guard let requestID = UUID(exactly: try row.blob(2)) else { throw CorruptRow() }
      return CoordinatorIdentity(
        nodeID: try row.text(0), publicKey: try row.blob(1), requestID: requestID,
        pinnedAt: try row.integer(3))
    }
  }
}

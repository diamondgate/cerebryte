import CerebryteProtocol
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

extension JobQueue {
  /// The identity the coordinator enrolled as; nil until its enrollment pinned one.
  public func coordinatorIdentity() throws(QueueRejection) -> CoordinatorIdentity? {
    try read { try $0.coordinatorIdentity() }
  }

  /// Pins the identity the coordinator's enrollment adopted. The same identity again is answered as pinned, so a step
  /// a restart repeats finds it done; any other is refused `conflicting_resubmission`.
  public func pinCoordinatorIdentity(
    nodeID: String, publicKey: CompositePublicKey, requestID: UUID
  ) throws(QueueRejection) -> CoordinatorIdentity {
    let pinning = CoordinatorIdentity(
      nodeID: nodeID, publicKey: publicKey.rawRepresentation, requestID: requestID, pinnedAt: now)
    return try write { connection in
      if let held = try connection.coordinatorIdentity() {
        guard held.nodeID == nodeID, held.publicKey == pinning.publicKey, held.requestID == requestID else {
          throw QueueRejection.conflictingResubmission
        }
        return held
      }
      try connection.run(
        """
        INSERT INTO coordinator_identity (slot, node_id, public_key, request_id, pinned_at)
        VALUES (1, ?1, ?2, ?3, ?4)
        """, .text(nodeID), .blob(pinning.publicKey), .blob(requestID.bytes), .integer(pinning.pinnedAt))
      return pinning
    }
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

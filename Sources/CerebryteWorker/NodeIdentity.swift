import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Who this worker is: the node id pinned in its database by enrollment, and the key it signs with, from
/// its state directory: `node-hardware-key` when enrollment made the key in the Secure Enclave, `node-key` otherwise.
/// Both are fixed once pinned; the key file is taken as the node's key only while its public key is the one pinned
/// with the id.
public struct NodeIdentity: Sendable {
  public let nodeID: String
  public let signingKey: any CompositeSigningKey

  public var publicKey: CompositePublicKey { signingKey.publicKey }

  /// Pins `nodeID` with `publicKey`, inside the caller's transaction; fails if an id is pinned already.
  static func pin(_ nodeID: String, publicKey: CompositePublicKey, in connection: Connection, at now: Int64)
    throws
  {
    try connection.run(
      "INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (1, ?1, ?2, ?3)", .text(nodeID),
      .blob(publicKey.rawRepresentation), .integer(now))
  }

  /// The identity enrollment pinned; refused when there is none, or the key file is not the pinned key.
  public static func load(stateDirectory: String, database: Database) throws(NodeIdentityError)
    -> NodeIdentity
  {
    guard let pinned = try pinnedNode(in: database) else { throw .notEnrolled }
    let key = try NodeKey.load(in: stateDirectory)
    guard pinned.publicKey == key.publicKey.rawRepresentation else { throw .keyNotPinned }
    return NodeIdentity(nodeID: pinned.nodeID, signingKey: key)
  }

  static func pinnedNode(in database: Database) throws(NodeIdentityError) -> (
    nodeID: String, publicKey: Data
  )? {
    do {
      return try database.withConnection { connection in
        try connection.row("SELECT node_id, public_key FROM node WHERE slot = 1") {
          (nodeID: try $0.text(0), publicKey: try $0.blob(1))
        }
      }
    } catch {
      throw .storage(String(describing: error))
    }
  }
}

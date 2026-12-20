import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

/// Who this client is: the id enrollment pinned in its database, and the identity key it signs with, kept in its
/// state directory as a node's is: `node-hardware-key` when enrollment made the key in the Secure Enclave,
/// `node-key` otherwise. Both are fixed once pinned; the key file is taken as the client's key only while its public
/// key is the one pinned with the id.
public enum ClientIdentity {
  /// Pins `id` with `publicKey`, inside the caller's transaction; fails if an id is pinned already.
  static func pin(_ id: String, publicKey: CompositePublicKey, in connection: Connection, at now: Int64)
    throws
  {
    try connection.run(
      "INSERT INTO identity (slot, identity_id, public_key, pinned_at) VALUES (1, ?1, ?2, ?3)", .text(id),
      .blob(publicKey.rawRepresentation), .integer(now))
  }

  /// The identity enrollment pinned, as a party to a session; refused when there is none, or the key file is not the
  /// pinned key.
  public static func load(stateDirectory: String, database: Database) throws(NodeIdentityError)
    -> SessionIdentity
  {
    guard let pinned = try pinned(in: database) else { throw .notEnrolled }
    let key = try NodeKey.load(in: stateDirectory)
    guard pinned.publicKey == key.publicKey.rawRepresentation else { throw .keyNotPinned }
    return SessionIdentity(id: pinned.id, key: key)
  }

  static func pinned(in database: Database) throws(NodeIdentityError) -> (id: String, publicKey: Data)? {
    do {
      return try database.withConnection { connection in
        try connection.row("SELECT identity_id, public_key FROM identity WHERE slot = 1") {
          (id: try $0.text(0), publicKey: try $0.blob(1))
        }
      }
    } catch {
      throw .storage(String(describing: error))
    }
  }
}

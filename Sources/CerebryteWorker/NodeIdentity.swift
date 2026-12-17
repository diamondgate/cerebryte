import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Who this worker is: the node id `init` pinned in its database, and the key it signs with, from `node-key` in
/// its state directory. Both are fixed at `init`; the key file is taken as the node's key only while its public key
/// is the one pinned with the id.
public struct NodeIdentity: Sendable {
  public let nodeID: String
  public let signingKey: SoftwareCompositeSigningKey

  public var publicKey: CompositePublicKey { signingKey.publicKey }

  /// Pins `nodeID` with the node's key, creating the key if there is none yet. Running it again with the same id
  /// changes nothing, including after a run that stopped between creating the key and pinning the id.
  public static func initialize(
    nodeID: String, stateDirectory: String, database: Database, at now: Int64
  ) throws(NodeIdentityError) -> NodeIdentity {
    guard Token.isValid(nodeID) else { throw .invalidNodeID }
    let pinned = try pinnedNode(in: database)
    if let pinned, pinned.nodeID != nodeID { throw .pinnedToAnotherNode(pinned.nodeID) }
    let path = NodeKeyFile.path(in: stateDirectory)
    let key: SoftwareCompositeSigningKey
    do throws(SigningKeyFileError) {
      if pinned == nil {
        key = try loadOrCreate(at: path)
      } else {
        key = try NodeKeyFile.load(at: path)
      }
    } catch {
      throw .keyFile(error)
    }
    if let pinned {
      guard pinned.publicKey == key.publicKey.rawRepresentation else { throw .keyNotPinned }
      return NodeIdentity(nodeID: nodeID, signingKey: key)
    }
    do {
      try database.withConnection { connection in
        try connection.run(
          "INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (1, ?1, ?2, ?3)", .text(nodeID),
          .blob(key.publicKey.rawRepresentation), .integer(now))
      }
    } catch {
      throw .storage(String(describing: error))
    }
    return NodeIdentity(nodeID: nodeID, signingKey: key)
  }

  /// The identity `init` pinned; refused when there is none, or the key file is not the pinned key.
  public static func load(stateDirectory: String, database: Database) throws(NodeIdentityError)
    -> NodeIdentity
  {
    guard let pinned = try pinnedNode(in: database) else { throw .notInitialised }
    let key: SoftwareCompositeSigningKey
    do {
      key = try NodeKeyFile.load(at: NodeKeyFile.path(in: stateDirectory))
    } catch {
      throw .keyFile(error)
    }
    guard pinned.publicKey == key.publicKey.rawRepresentation else { throw .keyNotPinned }
    return NodeIdentity(nodeID: pinned.nodeID, signingKey: key)
  }

  /// A key left by an earlier `init` that stopped before pinning is kept, never replaced.
  private static func loadOrCreate(at path: String) throws(SigningKeyFileError) -> SoftwareCompositeSigningKey
  {
    do {
      return try NodeKeyFile.create(at: path)
    } catch .alreadyExists {
      return try NodeKeyFile.load(at: path)
    }
  }

  private static func pinnedNode(in database: Database) throws(NodeIdentityError) -> (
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

/// Why the worker's identity could not be set up or loaded.
public enum NodeIdentityError: Error, Equatable, Sendable {
  /// Not a roster name: 1–255 printable ASCII bytes without spaces.
  case invalidNodeID
  /// `init` has not been run in this state directory.
  case notInitialised
  /// The state directory is pinned to another node id; it is never re-pinned.
  case pinnedToAnotherNode(String)
  /// The key file's public key is not the one pinned with the node id.
  case keyNotPinned
  case keyFile(SigningKeyFileError)
  case storage(String)
}

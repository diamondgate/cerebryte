import CerebryteProtocol
import CerebryteStorage
import Foundation

#if canImport(CryptoKit)
  import CerebryteSecureEnclave
#endif
#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Who this worker is: the node id pinned in its database, by enrollment or `init`, and the key it signs with, from
/// its state directory: `node-hardware-key` when enrollment made the key in the Secure Enclave, `node-key` otherwise.
/// Both are fixed once pinned; the key file is taken as the node's key only while its public key is the one pinned
/// with the id.
public struct NodeIdentity: Sendable {
  public let nodeID: String
  public let signingKey: any CompositeSigningKey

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
        try pin(nodeID, publicKey: key.publicKey, in: connection, at: now)
      }
    } catch {
      throw .storage(String(describing: error))
    }
    return NodeIdentity(nodeID: nodeID, signingKey: key)
  }

  /// Pins `nodeID` with `publicKey`, inside the caller's transaction; fails if an id is pinned already.
  static func pin(_ nodeID: String, publicKey: CompositePublicKey, in connection: Connection, at now: Int64)
    throws
  {
    try connection.run(
      "INSERT INTO node (slot, node_id, public_key, pinned_at) VALUES (1, ?1, ?2, ?3)", .text(nodeID),
      .blob(publicKey.rawRepresentation), .integer(now))
  }

  /// The identity `init` pinned; refused when there is none, or the key file is not the pinned key.
  public static func load(stateDirectory: String, database: Database) throws(NodeIdentityError)
    -> NodeIdentity
  {
    guard let pinned = try pinnedNode(in: database) else { throw .notInitialized }
    let key = try loadKey(in: stateDirectory)
    guard pinned.publicKey == key.publicKey.rawRepresentation else { throw .keyNotPinned }
    return NodeIdentity(nodeID: pinned.nodeID, signingKey: key)
  }

  /// The node key in `stateDirectory`: the Secure Enclave key when its file is there, `node-key` otherwise.
  static func loadKey(in stateDirectory: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    let hardware = HardwareNodeKey.path(in: stateDirectory)
    var info = stat()
    guard lstat(hardware, &info) != 0 else { return try HardwareNodeKey.load(at: hardware) }
    do {
      return try NodeKeyFile.load(at: NodeKeyFile.path(in: stateDirectory))
    } catch {
      throw .keyFile(error)
    }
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

/// Why the worker's identity could not be set up or loaded.
public enum NodeIdentityError: Error, Equatable, Sendable {
  /// Not a roster name: 1–255 printable ASCII bytes without spaces.
  case invalidNodeID
  /// `init` has not been run in this state directory.
  case notInitialized
  /// The state directory is pinned to another node id; it is never re-pinned.
  case pinnedToAnotherNode(String)
  /// The key file's public key is not the one pinned with the node id.
  case keyNotPinned
  case keyFile(SigningKeyFileError)
  /// The node key file made in the Secure Enclave could not be used: the detail says why.
  case hardwareKeyFile(String)
  case storage(String)
}

/// `node-hardware-key`: the node key enrollment creates in this Mac's Secure Enclave unless told to use a software
/// key. The worker service creates it itself, since a Secure Enclave key works only for the kind of process that
/// created it.
enum HardwareNodeKey {
  static let name = "node-hardware-key"

  static func path(in stateDirectory: String) -> String { "\(stateDirectory)/\(name)" }

  /// Whether this host can hold a node key in a Secure Enclave.
  static var isAvailable: Bool {
    #if canImport(CryptoKit)
      SecureEnclaveCompositeSigningKey.isAvailable
    #else
      false
    #endif
  }

  static func load(at path: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    #if canImport(CryptoKit)
      do {
        return try SecureEnclaveKeyFile.load(at: path)
      } catch {
        throw .hardwareKeyFile("\(error)")
      }
    #else
      throw .hardwareKeyFile("this host has no Secure Enclave")
    #endif
  }

  /// The key at `path`, created in the Secure Enclave when there is none yet.
  static func loadOrCreate(at path: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    #if canImport(CryptoKit)
      do {
        do {
          return try SecureEnclaveKeyFile.create(at: path)
        } catch .alreadyExists {
          return try SecureEnclaveKeyFile.load(at: path)
        }
      } catch {
        throw .hardwareKeyFile("\(error)")
      }
    #else
      throw .hardwareKeyFile("this host has no Secure Enclave")
    #endif
  }
}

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

/// The node key a device that enrolled as a node signs with, in its state directory: `node-hardware-key` when
/// enrollment made the key in the Secure Enclave, `node-key` otherwise.
public enum NodeKey {
  /// The node key in `stateDirectory`: the Secure Enclave key when its file is there, `node-key` otherwise.
  public static func load(in stateDirectory: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    guard try storage(in: stateDirectory) == .software else {
      return try HardwareNodeKey.load(at: HardwareNodeKey.path(in: stateDirectory))
    }
    do {
      return try NodeKeyFile.load(at: NodeKeyFile.path(in: stateDirectory))
    } catch {
      throw .keyFile(error)
    }
  }

  /// Where `load` takes the node key from: the Secure Enclave when anything is at its file's path, a link included,
  /// and `node-key` only when nothing is. Any other failure to look is a failure to load the key file, by its errno
  /// alone, so one that passes is not taken for a node with no such file, and a node that has none is not told of one.
  package static func storage(in stateDirectory: String) throws(NodeIdentityError) -> KeyStorage {
    var info = stat()
    guard lstat(HardwareNodeKey.path(in: stateDirectory), &info) != 0 else { return .hardware }
    let code = errno
    guard code == ENOENT else { throw .keyFile(.io(errno: code)) }
    return .software
  }
}

/// Why a node's identity could not be loaded.
public enum NodeIdentityError: Error, Equatable, Sendable {
  /// No node id is pinned in this state directory: it was never enrolled.
  case notEnrolled
  /// The key file's public key is not the one pinned with the node id.
  case keyNotPinned
  case keyFile(SigningKeyFileError)
  /// The node key file made in the Secure Enclave could not be used: the detail says why.
  case hardwareKeyFile(String)
  /// The file of a node key made in the Secure Enclave could not be written or read.
  case hardwareKeyStorage(StorageError)
  case storage(String)
}

extension NodeIdentityError: KeyLoadError {
  /// Transient only for a key file's system call that may pass (``KeyLoadFailure``): every other failure is the key's.
  public var keyLoadFailure: KeyLoadFailure {
    switch self {
    case .notEnrolled: .definite(cause: "not_enrolled")
    case .keyNotPinned: .definite(cause: "key_not_pinned")
    case .keyFile(let error): error.keyLoadFailure
    case .hardwareKeyFile: .definite(cause: "hardware_key_file")
    case .hardwareKeyStorage(.io(_, let code)): KeyLoadFailure(errno: code)
    case .hardwareKeyStorage: .definite(cause: "hardware_key_storage")
    case .storage: .definite(cause: "storage")
    }
  }
}

/// `node-hardware-key`: the node key enrollment creates in this Mac's Secure Enclave unless told to use a software
/// key. The service that enrolls creates it itself, since a Secure Enclave key works only for the kind of process that
/// created it.
package enum HardwareNodeKey {
  package static let name = "node-hardware-key"

  package static func path(in stateDirectory: String) -> String { "\(stateDirectory)/\(name)" }

  /// Whether this host can hold a node key in a Secure Enclave.
  package static var isAvailable: Bool {
    #if canImport(CryptoKit)
      SecureEnclaveCompositeSigningKey.isAvailable
    #else
      false
    #endif
  }

  package static func load(at path: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    #if canImport(CryptoKit)
      do {
        return try SecureEnclaveKeyFile.load(at: path)
      } catch .storage(let storage) {
        throw .hardwareKeyStorage(storage)
      } catch {
        throw .hardwareKeyFile("\(error)")
      }
    #else
      throw .hardwareKeyFile("this host has no Secure Enclave")
    #endif
  }

  /// The key at `path`, created in the Secure Enclave when there is none yet.
  package static func loadOrCreate(at path: String) throws(NodeIdentityError) -> any CompositeSigningKey {
    #if canImport(CryptoKit)
      do {
        do {
          return try SecureEnclaveKeyFile.create(at: path)
        } catch .alreadyExists {
          return try SecureEnclaveKeyFile.load(at: path)
        }
      } catch {
        if case .storage(let storage) = error { throw .hardwareKeyStorage(storage) }
        throw .hardwareKeyFile("\(error)")
      }
    #else
      throw .hardwareKeyFile("this host has no Secure Enclave")
    #endif
  }
}

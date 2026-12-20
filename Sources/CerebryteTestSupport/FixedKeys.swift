import CerebryteProtocol
import Crypto
import Foundation

extension SoftwareCompositeSigningKey {
  /// The same key for the same `label`, for a test whose expectations depend on what a key hashes to, such as the
  /// words of an enrollment fingerprint. Each component key is made from its own digest of the label.
  public static func fixed(_ label: String) throws -> SoftwareCompositeSigningKey {
    func digest(_ component: String) -> Data { Data(SHA256.hash(data: Data("\(component)/\(label)".utf8))) }
    let mldsa = try MLDSA65.PrivateKey(seedRepresentation: digest("mldsa"), publicKey: nil)
    let ecdsa = try P256.Signing.PrivateKey(rawRepresentation: digest("ecdsa"))
    return try SoftwareCompositeSigningKey(
      representation: mldsa.integrityCheckedRepresentation + ecdsa.rawRepresentation)
  }

  /// Writes this key as `directory`'s node key, as a step cut short by a restart leaves it.
  public func writeAsNodeKey(in directory: String) throws {
    let path = NodeKeyFile.path(in: directory)
    let written = FileManager.default.createFile(
      atPath: path, contents: Data("cerebryte-node-key-v1\n".utf8) + representation,
      attributes: [.posixPermissions: 0o600])
    guard written else { throw CocoaError(.fileWriteUnknown) }
  }
}

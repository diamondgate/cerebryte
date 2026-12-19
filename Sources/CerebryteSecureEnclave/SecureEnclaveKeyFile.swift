#if canImport(CryptoKit)
  import CerebryteProtocol
  import CerebryteStorage
  import Crypto
  import Foundation

  /// Why a Secure Enclave key file was refused.
  public enum SecureEnclaveKeyFileError: Error, Equatable, Sendable {
    case storage(StorageError)
    /// Not a Secure Enclave key file this engine wrote: another type tag, other lengths, a digest that does not
    /// match, or blobs that do not give back the public key recorded with them.
    case malformed
    /// A file is already at the path; it is never replaced.
    case alreadyExists
    /// The Secure Enclave did not create a key.
    case keyGenerationFailed
  }

  /// A ``SecureEnclaveCompositeSigningKey`` in a file of its own, mode 0600 and owned by the process's user:
  ///
  /// ```
  /// tag || u32 length || ML-DSA-65 blob || u32 length || P-256 blob || composite public key (2017 bytes)
  ///     || SHA-256 of everything before it
  /// ```
  ///
  /// The blobs are useless off this Mac's Secure Enclave. CryptoKit stops the process, rather than throwing, on
  /// some blobs that are not its own of that kind, so the tag, the lengths and the digest are all checked before
  /// any blob reaches it, and the key it gives back must have the public key recorded beside the blobs. The digest
  /// catches damage, not a writer: whoever can write the file can stop the worker anyway, by removing it.
  public enum SecureEnclaveKeyFile {
    package static let tag = Data("cerebryte-secure-enclave-key-v1\n".utf8)
    /// Each blob, at most: well above the few kilobytes the Secure Enclave writes.
    static let blobLimit = 16 << 10
    private static let publicKeyCount = 2017
    private static let digestCount = 32

    private static var sizeLimit: Int { tag.count + 2 * (4 + blobLimit) + publicKeyCount + digestCount }

    /// Creates a new key in the Secure Enclave and writes it to `path`, whole or not at all;
    /// ``SecureEnclaveKeyFileError/alreadyExists`` if anything is there.
    public static func create(at path: String) throws(SecureEnclaveKeyFileError)
      -> SecureEnclaveCompositeSigningKey
    {
      let key: SecureEnclaveCompositeSigningKey
      do {
        key = try SecureEnclaveCompositeSigningKey()
      } catch {
        throw .keyGenerationFailed
      }
      guard key.mldsaBlob.count <= blobLimit, key.ecdsaBlob.count <= blobLimit else {
        throw .keyGenerationFailed
      }
      var contents = tag
      for blob in [key.mldsaBlob, key.ecdsaBlob] {
        contents.append(contentsOf: bigEndian(UInt32(blob.count)))
        contents.append(blob)
      }
      contents.append(key.publicKey.rawRepresentation)
      contents.append(contentsOf: SHA256.hash(data: contents))
      do {
        try OwnerOnlyPath.writeNew(path, contents: contents)
      } catch {
        if case .io(_, errno: EEXIST) = error { throw .alreadyExists }
        throw .storage(error)
      }
      return key
    }

    /// Loads the key at `path`; never creates one.
    public static func load(at path: String) throws(SecureEnclaveKeyFileError)
      -> SecureEnclaveCompositeSigningKey
    {
      let read: Data?
      do {
        read = try OwnerOnlyPath.contents(of: path, limit: sizeLimit)
      } catch {
        throw .storage(error)
      }
      guard let contents = read, let parts = parse(contents) else { throw .malformed }
      let key: SecureEnclaveCompositeSigningKey
      do {
        key = try SecureEnclaveCompositeSigningKey(mldsaBlob: parts.mldsaBlob, ecdsaBlob: parts.ecdsaBlob)
      } catch {
        throw .malformed
      }
      guard key.publicKey.rawRepresentation == parts.publicKey else { throw .malformed }
      return key
    }

    /// The blobs and recorded public key, when the tag, every length and the digest are right.
    private static func parse(_ contents: Data) -> (mldsaBlob: Data, ecdsaBlob: Data, publicKey: Data)? {
      let bytes = [UInt8](contents)
      guard bytes.count > tag.count + digestCount, bytes.starts(with: tag) else { return nil }
      let body = bytes[..<(bytes.count - digestCount)]
      guard Data(SHA256.hash(data: body)) == Data(bytes[(bytes.count - digestCount)...]) else { return nil }
      var offset = tag.count
      var blobs: [Data] = []
      for _ in 0..<2 {
        guard body.count - offset >= 4 else { return nil }
        let count = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
        offset += 4
        guard (1...blobLimit).contains(count), body.count - offset >= count else { return nil }
        blobs.append(Data(bytes[offset..<(offset + count)]))
        offset += count
      }
      guard body.count - offset == publicKeyCount else { return nil }
      return (blobs[0], blobs[1], Data(bytes[offset..<body.count]))
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
      [UInt8(value >> 24), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
    }
  }
#endif

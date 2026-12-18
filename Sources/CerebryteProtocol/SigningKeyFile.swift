import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Why a signing key file was refused.
public enum SigningKeyFileError: Error, Equatable, Sendable {
  /// Group or others have any permission on the file.
  case insecurePermissions
  /// The file belongs to another user.
  case wrongOwner
  /// The path is a symlink, directory or other non-regular file.
  case notARegularFile
  /// Wrong type tag, wrong length, or the key fails its integrity check.
  case malformed
  /// A key file is already at the path; it is never replaced.
  case alreadyExists
  /// A system call failed with this errno.
  case io(errno: Int32)
}

/// **Development only.** Stores the development signing key, a software composite key that signs the
/// development roster so it stays verifiable across restarts. A roster signed by it is accepted only by a
/// verifier explicitly in development mode (``RosterTrust/insecureDevelopment(developmentKey:)``); production
/// verifiers refuse it.
///
/// The key is plain bytes on disk, protected only by file permissions (``TaggedKeyFile``). The caller chooses the
/// path.
public enum DevelopmentSigningKeyFile {
  private static let file = TaggedKeyFile<SoftwareCompositeSigningKey>(
    tag: Data("cerebryte-development-signing-key-v1\n".utf8))

  /// Loads the key at `path`, creating it on first run. Creation is atomic and never replaces an existing
  /// file: if another process creates it first, that key is loaded.
  public static func loadOrCreate(at path: String) throws(SigningKeyFileError) -> SoftwareCompositeSigningKey
  {
    do {
      return try file.load(at: path)
    } catch .io(errno: ENOENT) {
      do {
        return try file.create(at: path)
      } catch .alreadyExists {
        return try file.load(at: path)
      }
    }
  }
}

/// A worker node's identity key, `node-key` in its state directory, until enrollment brings a key held in secure
/// hardware. A software composite key: the roster records its protection as software.
///
/// Created once, when the node is initialized, and only loaded afterwards, so nothing ever replaces a node's key
/// in place. Plain bytes on disk, protected only by file permissions (``TaggedKeyFile``).
public enum NodeKeyFile {
  public static let name = "node-key"
  private static let file = TaggedKeyFile<SoftwareCompositeSigningKey>(
    tag: Data("cerebryte-node-key-v1\n".utf8))

  public static func path(in stateDirectory: String) -> String { "\(stateDirectory)/\(name)" }

  /// Creates a new node key at `path`; ``SigningKeyFileError/alreadyExists`` if anything is there.
  public static func create(at path: String) throws(SigningKeyFileError) -> SoftwareCompositeSigningKey {
    try file.create(at: path)
  }

  /// Loads the node key at `path`; never creates one.
  public static func load(at path: String) throws(SigningKeyFileError) -> SoftwareCompositeSigningKey {
    try file.load(at: path)
  }
}

/// A secret a ``TaggedKeyFile`` keeps: always the same number of bytes, checked when they are read back.
package protocol TaggedSecret: Sendable {
  /// The length of ``representation``; a file holding any other length is malformed.
  static var representationCount: Int { get }
  /// A fresh secret from the system's cryptographically secure generator.
  static func generate() throws -> Self
  /// Refuses bytes that are not a valid secret of this type.
  init(representation: Data) throws
  var representation: Data { get }
}

/// A fixed-length secret in a file of its own, behind a type tag checked before the secret's bytes are used, so
/// no other file is ever loaded as this kind of secret. The file is created with mode 0600 and refused when group
/// or others have any access or another user owns it.
package struct TaggedKeyFile<Secret: TaggedSecret>: Sendable {
  let tag: Data

  package init(tag: Data) { self.tag = tag }

  package func load(at path: String) throws(SigningKeyFileError) -> Secret {
    // O_NOFOLLOW refuses a symlink in the last component; fstat on the open descriptor checks the same file
    // that is read.
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard descriptor >= 0 else { throw errno == ELOOP ? .notARegularFile : .io(errno: errno) }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .io(errno: errno) }
    guard info.st_mode & S_IFMT == S_IFREG else { throw .notARegularFile }
    guard info.st_uid == geteuid() else { throw .wrongOwner }
    guard info.st_mode & 0o077 == 0 else { throw .insecurePermissions }

    let bytes = try readAll(descriptor, limit: tag.count + Secret.representationCount)
    guard bytes.count == tag.count + Secret.representationCount, bytes.prefix(tag.count) == tag,
      let secret = try? Secret(representation: Data(bytes.dropFirst(tag.count)))
    else { throw .malformed }
    return secret
  }

  /// Creates a new secret at `path`, atomically: the complete file appears under its name or nothing does, and
  /// an existing file is never replaced.
  package func create(at path: String) throws(SigningKeyFileError) -> Secret {
    let secret: Secret
    do {
      secret = try Secret.generate()
    } catch {
      throw .malformed
    }
    let temporary = "\(path).\(randomBytes(count: 8).map { String(format: "%02x", $0) }.joined()).tmp"
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw .io(errno: errno) }
    let published: Bool
    do {
      // Removes the temporary name on every path out of this block, before the directory is synced.
      defer { unlink(temporary) }
      do {
        defer { close(descriptor) }
        // The umask can only clear bits; fchmod makes the mode exactly 0600 whatever it is.
        guard fchmod(descriptor, 0o600) == 0 else { throw SigningKeyFileError.io(errno: errno) }
        try writeAll(tag + secret.representation, to: descriptor)
        guard fsync(descriptor) == 0 else { throw SigningKeyFileError.io(errno: errno) }
      }
      // link(2) publishes the complete file under its final name and fails if the name exists, unlike
      // rename(2).
      published = link(temporary, path) == 0
      if !published, errno != EEXIST { throw .io(errno: errno) }
    }
    guard published else { throw .alreadyExists }
    syncDirectory(containing: path)
    return secret
  }

  /// Makes the new directory entry durable, so a crash cannot lose a key already in use. Best effort: the key
  /// is published once linked, so a failure here is not reported as a failure to create it.
  private func syncDirectory(containing path: String) {
    let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
    let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard descriptor >= 0 else { return }
    defer { close(descriptor) }
    _ = fsync(descriptor)
  }

  private func readAll(_ descriptor: Int32, limit: Int) throws(SigningKeyFileError) -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while result.count <= limit {
      let count = read(descriptor, &buffer, buffer.count)
      if count < 0 {
        guard errno == EINTR else { throw .io(errno: errno) }
        continue
      }
      if count == 0 { break }
      result.append(contentsOf: buffer[0..<count])
    }
    return result
  }

  private func writeAll(_ bytes: Data, to descriptor: Int32) throws(SigningKeyFileError) {
    var remaining = bytes[...]
    while !remaining.isEmpty {
      let count = remaining.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
      if count < 0 {
        guard errno == EINTR else { throw .io(errno: errno) }
        continue
      }
      remaining = remaining.dropFirst(count)
    }
  }
}

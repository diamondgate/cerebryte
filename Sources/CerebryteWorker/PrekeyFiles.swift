import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// A private prekey this worker holds: the key, and the signed `prekey` that publishes its public half.
struct WorkerPrekey: Sendable {
  /// The prekey object's unique id, which a box names the prekey by.
  let id: UUID
  let key: PrekeyPrivateKey
  /// The signed `prekey`, exact bytes.
  let object: Data
  let issuedAt: Int64
  let expiresAt: Int64
  /// The epoch it was signed under.
  let epoch: UInt64

  /// Whether `other` is the newer: signed under a later epoch, which no verifier refuses as stale, then by the
  /// coordinator's and a submitter's rule, the later issued, then the later expiring, then the greater id.
  func isOlder(than other: WorkerPrekey) -> Bool {
    if epoch != other.epoch { return epoch < other.epoch }
    if issuedAt != other.issuedAt { return issuedAt < other.issuedAt }
    if expiresAt != other.expiresAt { return expiresAt < other.expiresAt }
    return withUnsafeBytes(of: id.uuid) { Data($0) }
      .lexicographicallyPrecedes(withUnsafeBytes(of: other.id.uuid) { Data($0) })
  }
}

/// Why the worker's prekey files could not be used.
public enum PrekeyFileError: Error, Equatable, Sendable {
  case storage(StorageError)
  /// A file named as a prekey that is not one this node wrote: damaged, or put there. The worker does not start
  /// until it is looked at, since a job sealed to that prekey could not be opened.
  case malformed(path: String)
}

/// The private prekeys, each a file of its own in `prekeys/` in the state directory, named by its prekey id
/// (docs/spec/worker.md, "Prekeys"): a type tag, the key's 64-byte integrity-checked representation, then the signed
/// `prekey`. Files are mode 0600 in a directory of mode 0700, owned by the worker's user, never behind a symbolic
/// link. Never in `worker.sqlite`, whose snapshots would keep a key after it is deleted.
public struct PrekeyFiles: Sendable {
  public static let directoryName = "prekeys"
  static let tag = Data("cerebryte-prekey-v1\n".utf8)
  /// The largest signed prekey kept: the coordinator's limit too.
  static let objectLimit = 64 << 10

  public let directory: String

  public init(stateDirectory: String) { directory = "\(stateDirectory)/\(Self.directoryName)" }

  /// Every prekey held, creating the directory when missing. A file a crash left half written is removed: a file
  /// appears under its prekey id only once complete.
  func load(nodeID: String) throws(PrekeyFileError) -> [WorkerPrekey] {
    do {
      try OwnerOnlyPath.ensureDirectory(directory)
    } catch {
      throw .storage(error)
    }
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: directory).sorted()
    } catch {
      throw .storage(.io(path: directory, errno: EIO))
    }
    var held: [WorkerPrekey] = []
    for name in names {
      if name.hasPrefix("."), name.hasSuffix(".tmp") {
        unlink(path(of: name))
        continue
      }
      guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name else { continue }
      held.append(try read(id, nodeID: nodeID))
    }
    return held
  }

  /// Keeps `key` with the signed prekey `object` that publishes it, durably, before anything is sealed to it.
  @discardableResult
  func store(key: PrekeyPrivateKey, object: Data, nodeID: String) throws(PrekeyFileError) -> WorkerPrekey {
    guard let prekey = Self.prekey(key: key, object: object, nodeID: nodeID) else {
      throw .malformed(path: directory)
    }
    do {
      try OwnerOnlyPath.ensureDirectory(directory)
      try OwnerOnlyPath.writeNew(path(of: prekey.id), contents: Self.tag + key.representation + object)
    } catch {
      throw .storage(error)
    }
    return prekey
  }

  func delete(_ id: UUID) throws(PrekeyFileError) {
    guard unlink(path(of: id)) == 0 || errno == ENOENT else {
      throw .storage(.io(path: path(of: id), errno: errno))
    }
  }

  func path(of id: UUID) -> String { path(of: id.uuidString.lowercased()) }

  private func path(of name: String) -> String { "\(directory)/\(name)" }

  private func read(_ id: UUID, nodeID: String) throws(PrekeyFileError) -> WorkerPrekey {
    let path = path(of: id)
    let contents: Data?
    do {
      contents = try OwnerOnlyPath.contents(
        of: path, limit: Self.tag.count + PrekeyPrivateKey.representationCount + Self.objectLimit)
    } catch {
      throw .storage(error)
    }
    let keyEnd = Self.tag.count + PrekeyPrivateKey.representationCount
    guard let contents, contents.count > keyEnd, contents.prefix(Self.tag.count) == Self.tag,
      let key = try? PrekeyPrivateKey(representation: Data(contents[Self.tag.count..<keyEnd])),
      let prekey = Self.prekey(key: key, object: Data(contents[keyEnd...]), nodeID: nodeID), prekey.id == id
    else { throw .malformed(path: path) }
    return prekey
  }

  /// The prekey `object` publishes `key` as, if it is one: a `prekey` this node signed whose public key is `key`'s.
  private static func prekey(key: PrekeyPrivateKey, object: Data, nodeID: String) -> WorkerPrekey? {
    guard object.count <= objectLimit, let parsed = try? SignedObject(parsing: object),
      parsed.header.objectType == .prekey, parsed.header.signer == .rosterKey(nodeID),
      let body = try? StrictJSONBody.decode(PrekeyBody.self, from: parsed.body),
      body.publicKey == key.publicKeyRepresentation
    else { return nil }
    let header = parsed.header
    return WorkerPrekey(
      id: header.uniqueID, key: key, object: object, issuedAt: header.issuedAt, expiresAt: header.expiresAt,
      epoch: header.epoch)
  }
}

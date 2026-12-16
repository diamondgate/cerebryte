import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The state database files this process has open, by device and inode.
///
/// POSIX advisory locks belong to the process: closing any descriptor on a file drops all of them, including
/// SQLite's lock for a database the process has open. So a database open in this process is refused before
/// anything opens its file again, and opening is serialised so no two opens interleave.
enum OpenDatabases {
  struct FileID: Hashable {
    let device: UInt64
    let inode: UInt64
  }

  /// Holds a file's place in the registry; releasing it lets the file be opened again.
  final class Registration: Sendable {
    let file: FileID

    fileprivate init(_ file: FileID) { self.file = file }

    deinit { open.withLock { _ = $0.remove(file) } }
  }

  private static let open = Mutex<Set<FileID>>([])
  /// Serialises opening, separately from the set, which `Registration.deinit` takes.
  private static let opening = Mutex(())

  /// Runs `body`, which opens the database at `path`, unless this process already has it open; then registers
  /// the file `body` opened.
  static func opening<T>(
    _ path: String, _ body: () throws(StorageError) -> T
  ) throws(StorageError) -> (T, Registration) {
    try opening.withLock { _ throws(StorageError) in
      if let existing = fileID(path), open.withLock({ $0.contains(existing) }) {
        throw .alreadyOpenInThisProcess
      }
      let opened = try body()
      guard let file = fileID(path) else { throw .io(path: path, errno: errno) }
      guard open.withLock({ $0.insert(file).inserted }) else { throw .alreadyOpenInThisProcess }
      return (opened, Registration(file))
    }
  }

  /// The file's identity, without opening it; nil if it does not exist.
  private static func fileID(_ path: String) -> FileID? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    // dev_t is signed on Darwin; the bit pattern is the identity, so it is kept, never range-checked.
    return FileID(
      device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
  }
}

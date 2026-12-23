import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// State lives in owner-only paths: directories mode 0700 and files 0600, owned by the effective user, with no
/// symbolic link anywhere in the path. The database holds no secrets, but the replay store's integrity depends
/// on it.
///
/// Never use these checks on the file of a database this process has open (``OpenDatabases`` enforces it for
/// state databases). They open and close a descriptor on the file, and closing any descriptor drops every
/// POSIX advisory lock the process holds on that file, including SQLite's lock for the open database.
package enum OwnerOnlyPath {
  /// The directory must exist, be a real directory (not a symlink), belong to us and be closed to others.
  package static func checkDirectory(_ path: String) throws(StorageError) {
    try refuseSymbolicLinks(in: path)
    var info = stat()
    guard lstat(path, &info) == 0 else { throw .io(path: path, errno: errno) }
    guard info.st_mode & S_IFMT != S_IFLNK else { throw .symbolicLinkInPath(path: path) }
    guard info.st_mode & S_IFMT == S_IFDIR else { throw .notADirectory(path: path) }
    guard info.st_uid == geteuid() else { throw .wrongOwner(path: path) }
    guard info.st_mode & 0o077 == 0 else { throw .insecurePermissions(path: path) }
  }

  /// Creates the directory with mode 0700 if it is missing, then checks it. A symbolic link in the path is refused
  /// first, so nothing is created where one points.
  package static func ensureDirectory(_ path: String) throws(StorageError) {
    try refuseSymbolicLinks(in: path)
    if mkdir(path, 0o700) != 0, errno != EEXIST { throw .io(path: path, errno: errno) }
    try checkDirectory(path)
  }

  /// Opens or creates a regular file: created mode 0600; refused if it is a symlink, not regular, owned by
  /// someone else or open to group or others.
  static func prepareFile(_ path: String) throws(StorageError) {
    try check(path, flags: O_RDWR | O_CREAT)
  }

  /// Creates a new, empty file with mode 0600; fails if anything exists at the path.
  static func createExclusively(_ path: String) throws(StorageError) {
    try check(path, flags: O_RDWR | O_CREAT | O_EXCL)
  }

  /// Checks an existing file without creating it.
  static func checkFile(_ path: String) throws(StorageError) {
    try check(path, flags: O_RDONLY)
  }

  /// Refuses a symbolic link as any component of `path`, checked here rather than left to the SQLite build.
  /// Components that do not exist yet are fine: they are created as real files or directories.
  static func refuseSymbolicLinks(in path: String) throws(StorageError) {
    var prefix = path.hasPrefix("/") ? "" : "."
    for component in path.split(separator: "/", omittingEmptySubsequences: true) {
      prefix += "/\(component)"
      var info = stat()
      guard lstat(prefix, &info) == 0 else {
        guard errno == ENOENT else { throw .io(path: prefix, errno: errno) }
        return
      }
      guard info.st_mode & S_IFMT != S_IFLNK else { throw .symbolicLinkInPath(path: prefix) }
    }
  }

  /// Reads an existing owner-only file through the descriptor its checks were made on: at most `limit` bytes,
  /// or nil when it is longer.
  package static func contents(of path: String, limit: Int) throws(StorageError) -> Data? {
    try contentsAndIdentity(of: path, limit: limit).contents
  }

  /// Which file a path named as it was read: its device and inode.
  package struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
  }

  /// ``contents(of:limit:)``, and which file was read.
  package static func contentsAndIdentity(of path: String, limit: Int) throws(StorageError) -> (
    contents: Data?, identity: FileIdentity
  ) {
    let descriptor = try openChecked(path, flags: O_RDONLY)
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .io(path: path, errno: errno) }
    let identity = FileIdentity(device: info.st_dev, inode: info.st_ino)
    var contents = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while contents.count <= limit {
      let count = read(descriptor, &buffer, buffer.count)
      if count < 0 {
        guard errno == EINTR else { throw .io(path: path, errno: errno) }
        continue
      }
      if count == 0 { return (contents, identity) }
      contents.append(contentsOf: buffer[0..<count])
    }
    return (nil, identity)
  }

  /// Removes the file at `path` only while it is still the one `identity` names, so a file put in its place since
  /// it was read is left. Nothing there, or another file, is no error.
  package static func remove(_ path: String, ifStill identity: FileIdentity) throws(StorageError) {
    var info = stat()
    guard lstat(path, &info) == 0 else {
      guard errno == ENOENT else { throw .io(path: path, errno: errno) }
      return
    }
    guard FileIdentity(device: info.st_dev, inode: info.st_ino) == identity else { return }
    guard unlink(path) == 0 || errno == ENOENT else { throw .io(path: path, errno: errno) }
  }

  /// Places a new file with mode 0600 at `path`, whole or not at all, and durably; fails if anything exists
  /// there. The contents go to a new file beside it first, which is then hard-linked into place: unlike a
  /// rename, a link never replaces what is there.
  package static func writeNew(_ path: String, contents: Data) throws(StorageError) {
    try place(path, contents: contents) { link($0, $1) }
  }

  /// Places a new file with mode 0600 at `path`, whole or not at all, and durably, in place of any file there:
  /// the contents go to a new file beside it first, which is then renamed over it, so a reader finds the old file
  /// or the new one, never part of either. A symbolic link at `path` is refused, not replaced.
  package static func replace(_ path: String, contents: Data) throws(StorageError) {
    try place(path, contents: contents) { rename($0, $1) }
  }

  /// Writes `contents` to a new file beside `path`, puts it at `path` with `move`, and makes that durable.
  private static func place(
    _ path: String, contents: Data, with move: (String, String) -> Int32
  ) throws(StorageError) {
    try refuseSymbolicLinks(in: path)
    let slash = path.lastIndex(of: "/")
    let directory = slash.map { $0 == path.startIndex ? "/" : String(path[..<$0]) } ?? "."
    let name = slash.map { String(path[path.index(after: $0)...]) } ?? path
    let aside = "\(directory)/.\(name).\(UUID().uuidString).tmp"
    try writeExclusive(aside, contents: contents)
    defer { unlink(aside) }
    guard move(aside, path) == 0 else { throw .io(path: path, errno: errno) }
    let directoryDescriptor = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directoryDescriptor >= 0 else { throw .io(path: directory, errno: errno) }
    defer { close(directoryDescriptor) }
    guard fsync(directoryDescriptor) == 0 else { throw .io(path: directory, errno: errno) }
  }

  /// Writes `contents` to a new file with mode 0600, durably; fails if anything exists at the path, and
  /// removes the file it created if a later step fails.
  private static func writeExclusive(_ path: String, contents: Data) throws(StorageError) {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw .io(path: path, errno: errno) }
    // Registered once the file is ours, before anything can fail: a partial file never stays behind.
    var written = false
    defer {
      close(descriptor)
      if !written { unlink(path) }
    }
    // The umask can only clear bits; fchmod makes the mode exactly 0600 whatever it is.
    guard fchmod(descriptor, 0o600) == 0 else { throw .io(path: path, errno: errno) }
    var remaining = contents[...]
    while !remaining.isEmpty {
      let count = remaining.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
      if count < 0 {
        guard errno == EINTR else { throw .io(path: path, errno: errno) }
        continue
      }
      remaining = remaining.dropFirst(count)
    }
    guard fsync(descriptor) == 0 else { throw .io(path: path, errno: errno) }
    written = true
  }

  private static func check(_ path: String, flags: Int32) throws(StorageError) {
    close(try openChecked(path, flags: flags))
  }

  private static func openChecked(_ path: String, flags: Int32) throws(StorageError) -> Int32 {
    try refuseSymbolicLinks(in: path)
    // O_NOFOLLOW refuses a symlink in the last component again, closing the gap since the walk; fstat checks
    // the file actually opened.
    let descriptor = open(path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard descriptor >= 0 else {
      throw errno == ELOOP ? .symbolicLinkInPath(path: path) : .io(path: path, errno: errno)
    }
    var info = stat()
    let checked: StorageError? =
      if fstat(descriptor, &info) != 0 {
        .io(path: path, errno: errno)
      } else if info.st_mode & S_IFMT != S_IFREG {
        .notARegularFile(path: path)
      } else if info.st_uid != geteuid() {
        .wrongOwner(path: path)
      } else if info.st_mode & 0o077 != 0 {
        .insecurePermissions(path: path)
      } else {
        nil
      }
    if let checked {
      close(descriptor)
      throw checked
    }
    return descriptor
  }
}

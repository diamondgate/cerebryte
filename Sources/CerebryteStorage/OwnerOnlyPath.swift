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
enum OwnerOnlyPath {
  /// The directory must exist, be a real directory (not a symlink), belong to us and be closed to others.
  static func checkDirectory(_ path: String) throws(StorageError) {
    try refuseSymbolicLinks(in: path)
    var info = stat()
    guard lstat(path, &info) == 0 else { throw .io(path: path, errno: errno) }
    guard info.st_mode & S_IFMT != S_IFLNK else { throw .symbolicLinkInPath(path: path) }
    guard info.st_mode & S_IFMT == S_IFDIR else { throw .notADirectory(path: path) }
    guard info.st_uid == geteuid() else { throw .wrongOwner(path: path) }
    guard info.st_mode & 0o077 == 0 else { throw .insecurePermissions(path: path) }
  }

  /// Creates the directory with mode 0700 if it is missing, then checks it.
  static func ensureDirectory(_ path: String) throws(StorageError) {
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

  private static func check(_ path: String, flags: Int32) throws(StorageError) {
    try refuseSymbolicLinks(in: path)
    // O_NOFOLLOW refuses a symlink in the last component again, closing the gap since the walk; fstat checks
    // the file actually opened.
    let descriptor = open(path, flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
    guard descriptor >= 0 else {
      throw errno == ELOOP ? .symbolicLinkInPath(path: path) : .io(path: path, errno: errno)
    }
    defer { close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .io(path: path, errno: errno) }
    guard info.st_mode & S_IFMT == S_IFREG else { throw .notARegularFile(path: path) }
    guard info.st_uid == geteuid() else { throw .wrongOwner(path: path) }
    guard info.st_mode & 0o077 == 0 else { throw .insecurePermissions(path: path) }
  }
}

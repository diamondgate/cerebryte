import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Reading the client's settings files, whose contents are untrusted: only regular files, and only so much.
package enum ConfigFile {
  package static let sizeLimit = 1 << 16
  package static let tooLong = "longer than \(sizeLimit) bytes"

  package enum Refusal: String, Error {
    case notRegular = "not a regular file"
    case unreadable = "cannot be read"
  }

  /// The regular file at `path`: what `fstat` says of the descriptor it was read through, so that checks made on
  /// it hold for the bytes returned, and those bytes, nil when there are more than `sizeLimit`. Nil when nothing
  /// is at `path`. A symbolic link there is refused.
  package static func read(at path: String) throws(Refusal) -> (info: stat, contents: Data?)? {
    // O_NONBLOCK: opening a pipe that nothing writes to would otherwise wait for a writer.
    let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      if errno == ENOENT { return nil }
      throw errno == ELOOP ? .notRegular : .unreadable
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .unreadable }
    guard info.st_mode & S_IFMT == S_IFREG else { throw .notRegular }
    let data: Data
    do {
      data = try file.read(upToCount: sizeLimit + 1) ?? Data()
    } catch {
      throw .unreadable
    }
    return (info, data.count <= sizeLimit ? data : nil)
  }
}

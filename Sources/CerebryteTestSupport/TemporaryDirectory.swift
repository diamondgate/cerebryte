import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// A fresh owner-only directory per test, removed when released.
public final class TemporaryDirectory: Sendable {
  public let path: String

  /// Under the resolved temporary directory: on macOS it is reached through the `/var` symbolic link, and
  /// SQLite refuses database paths with symbolic links in them.
  public init() throws {
    let unresolved = FileManager.default.temporaryDirectory
      .appendingPathComponent("cerebryte-test-\(UUID().uuidString)").path
    guard mkdir(unresolved, 0o700) == 0, let resolved = realpath(unresolved, nil) else {
      throw POSIXError(.init(rawValue: errno) ?? .EIO)
    }
    defer { free(resolved) }
    path = String(cString: resolved)
  }

  deinit { try? FileManager.default.removeItem(atPath: path) }

  public func file(_ name: String) -> String { "\(path)/\(name)" }

  public func mode(of path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return (attributes[.posixPermissions] as? Int ?? -1) & 0o777
  }
}

/// Everything under `directory`, by path relative to it: each file's bytes, and nil for a directory.
public func contents(ofDirectory directory: String) throws -> [String: Data?] {
  var contents: [String: Data?] = [:]
  for path in try FileManager.default.subpathsOfDirectory(atPath: directory) {
    var isDirectory: ObjCBool = false
    let full = "\(directory)/\(path)"
    guard FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory) else { continue }
    contents[path] = isDirectory.boolValue ? .some(nil) : try Data(contentsOf: URL(fileURLWithPath: full))
  }
  return contents
}

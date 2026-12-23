import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// A file replaced is whole and owner-only, in place of one open to others or missing, and nothing is left beside
/// it.
@Test(.timeLimit(.minutes(1)), arguments: [nil, 0o644] as [mode_t?])
func aReplacedFileIsWholeAndOwnerOnly(existing: mode_t?) throws {
  let directory = try TemporaryDirectory()
  let path = directory.file("kept.json")
  if let existing {
    #expect(FileManager.default.createFile(atPath: path, contents: Data("old".utf8)))
    #expect(chmod(path, existing) == 0)
  }
  try OwnerOnlyPath.replace(path, contents: Data("new".utf8))
  #expect(FileManager.default.contents(atPath: path) == Data("new".utf8))
  #expect(try directory.mode(of: path) == 0o600)
  #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["kept.json"])
}

/// A symbolic link where the file goes is refused, and what it points to is left as it was.
@Test(.timeLimit(.minutes(1))) func aSymbolicLinkIsNotReplaced() throws {
  let directory = try TemporaryDirectory()
  let target = directory.file("target.json")
  try OwnerOnlyPath.writeNew(target, contents: Data("target".utf8))
  let path = directory.file("kept.json")
  #expect(symlink(target, path) == 0)
  #expect(throws: StorageError.symbolicLinkInPath(path: path)) {
    try OwnerOnlyPath.replace(path, contents: Data("new".utf8))
  }
  #expect(FileManager.default.contents(atPath: target) == Data("target".utf8))
  let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
  #expect(Set(names) == ["kept.json", "target.json"])
}

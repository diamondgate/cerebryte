import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The scrape token file (docs/operations.md, "Scraping the metrics"): made once, mode 0600, owned by the process's
// user, and refused when anyone else could read or replace it.

private func text(of path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

private func owner(of path: String) -> uid_t? {
  var info = stat()
  return lstat(path, &info) == 0 ? info.st_uid : nil
}

@Test(.timeLimit(.minutes(1))) func theTokenFileIsMadeOwnerOnlyTheFirstTime() throws {
  let state = try TemporaryDirectory()
  let path = ScrapeToken.path(inStateDirectory: state.path)
  #expect(path == state.file("metrics-scrape-token"))
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  #expect(try state.mode(of: path) == 0o600)
  #expect(owner(of: path) == geteuid())
  let written = try text(of: path)
  #expect(written.wholeMatch(of: /[0-9a-f]{64}/) != nil)
  #expect(token.accepts(written))
}

@Test(.timeLimit(.minutes(1))) func theTokenIsKeptAcrossStarts() throws {
  let state = try TemporaryDirectory()
  let first = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let written = try text(of: ScrapeToken.path(inStateDirectory: state.path))
  let second = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  #expect(try text(of: ScrapeToken.path(inStateDirectory: state.path)) == written)
  #expect(first.accepts(written))
  #expect(second.accepts(written))
}

@Test(.timeLimit(.minutes(1))) func twoStateDirectoriesHoldTwoTokens() throws {
  let one = try TemporaryDirectory()
  let other = try TemporaryDirectory()
  _ = try ScrapeToken.loadOrCreate(inStateDirectory: one.path)
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: other.path)
  let first = try text(of: ScrapeToken.path(inStateDirectory: one.path))
  #expect(first != (try text(of: ScrapeToken.path(inStateDirectory: other.path))))
  #expect(!token.accepts(first))
}

@Test(.timeLimit(.minutes(1))) func onlyTheTokenItselfIsAccepted() throws {
  let state = try TemporaryDirectory()
  let token = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let written = try text(of: ScrapeToken.path(inStateDirectory: state.path))
  let lastChanged = String(written.dropLast()) + (written.hasSuffix("0") ? "1" : "0")
  let refused = [
    "", String(written.dropLast()), written + "0", written + "\n", " " + written, written.uppercased(),
    lastChanged,
    String(repeating: "0", count: 64),
  ]
  for presented in refused where presented != written {
    #expect(!token.accepts(presented), "\(presented)")
  }
  #expect(token.accepts(written))
}

@Test(.timeLimit(.minutes(1)), arguments: [0o640, 0o604, 0o660, 0o644, 0o606, 0o700, 0o610])
func aTokenFileOpenToOthersIsRefused(mode: Int) throws {
  let state = try TemporaryDirectory()
  _ = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  let path = ScrapeToken.path(inStateDirectory: state.path)
  #expect(chmod(path, mode_t(mode)) == 0)
  if mode & 0o077 == 0 {
    // Wider for the owner alone is still owner-only.
    _ = try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
    return
  }
  #expect(throws: ScrapeTokenError.unusable(.insecurePermissions(path: path))) {
    try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  }
}

@Test(.timeLimit(.minutes(1))) func aStateDirectoryOpenToOthersIsRefused() throws {
  let state = try TemporaryDirectory()
  #expect(chmod(state.path, 0o755) == 0)
  #expect(throws: ScrapeTokenError.unusable(.insecurePermissions(path: state.path))) {
    try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
  }
  #expect(!FileManager.default.fileExists(atPath: ScrapeToken.path(inStateDirectory: state.path)))
}

@Test(.timeLimit(.minutes(1))) func aSymbolicLinkInPlaceOfTheTokenIsRefused() throws {
  let state = try TemporaryDirectory()
  let elsewhere = state.file("elsewhere")
  try Data(String(repeating: "a", count: 64).utf8).write(to: URL(fileURLWithPath: elsewhere))
  #expect(chmod(elsewhere, 0o600) == 0)
  let path = ScrapeToken.path(inStateDirectory: state.path)
  #expect(symlink(elsewhere, path) == 0)
  #expect(throws: ScrapeTokenError.self) { try ScrapeToken.loadOrCreate(inStateDirectory: state.path) }
}

@Test(.timeLimit(.minutes(1))) func aFileThatIsNotATokenIsRefusedAndKept() throws {
  let contents = [
    String(repeating: "a", count: 63), String(repeating: "a", count: 65), String(repeating: "A", count: 64),
    String(repeating: "a", count: 64) + "\n", String(repeating: "g", count: 64), "",
  ]
  for content in contents {
    let state = try TemporaryDirectory()
    let path = ScrapeToken.path(inStateDirectory: state.path)
    try Data(content.utf8).write(to: URL(fileURLWithPath: path))
    #expect(chmod(path, 0o600) == 0)
    #expect(throws: ScrapeTokenError.malformed(path: path), "\(content)") {
      try ScrapeToken.loadOrCreate(inStateDirectory: state.path)
    }
    #expect(try text(of: path) == content)
  }
}

/// A file another user owns, such as a system binary, is refused before it is read. Not when the tests run as root,
/// who owns it.
@Test(.timeLimit(.minutes(1)), .enabled(if: geteuid() != 0))
func aTokenFileAnotherUserOwnsIsRefused() throws {
  let path = "/usr/bin/env"
  #expect(owner(of: path) != geteuid())
  #expect(throws: ScrapeTokenError.unusable(.wrongOwner(path: path))) { try ScrapeToken.load(at: path) }
}

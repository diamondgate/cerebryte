import Foundation
import Testing

// `Connection.execute(built:)` runs SQL built at run time, so it is SPI that only test support may import: the
// engine runs literal SQL alone. These read the package's sources and fail if the engine reaches the entry point.
//
// A commit hook is how a connection refuses commits while a transaction body runs, and SQLite reports its refusal as
// `SQLITE_CONSTRAINT_COMMITHOOK`, which the engine reads as `rolled_back`. Only the connection may install one, so that
// code never stands for anything else.

private let packageDirectory = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Test(.timeLimit(.minutes(1))) func onlyTestSupportAndTestsImportTheTestingSPI() throws {
  var testSupportImports = 0
  for file in try swiftFiles(under: ["Sources", "Tests"]) {
    let imports = testingSPIImports(in: try String(contentsOf: file, encoding: .utf8))
    guard imports > 0 else { continue }
    if isUnder(file, "Sources/CerebryteTestSupport") {
      testSupportImports += imports
    } else if !isUnder(file, "Tests") {
      Issue.record("\(relativePath(of: file)) imports CerebryteStorage's Testing SPI")
    }
  }
  #expect(testSupportImports > 0, "found no Testing SPI import under Sources/CerebryteTestSupport")
}

@Test(.timeLimit(.minutes(1))) func noEngineSourceRunsBuiltSQL() throws {
  let files = try swiftFiles(under: ["Sources"])
  var testSupportCalls = 0
  for file in files {
    let calls = builtSQLCalls(in: try String(contentsOf: file, encoding: .utf8))
    guard calls > 0 else { continue }
    if isUnder(file, "Sources/CerebryteTestSupport") {
      testSupportCalls += calls
    } else {
      Issue.record("\(relativePath(of: file)) runs built SQL")
    }
  }
  #expect(files.count > 50, "found only \(files.count) sources under \(packageDirectory.path)")
  #expect(testSupportCalls > 0, "found no use of built SQL under Sources/CerebryteTestSupport")
}

@Test(.timeLimit(.minutes(1))) func onlyTheConnectionInstallsACommitHook() throws {
  var installs = 0
  for file in try swiftFiles(under: ["Sources"]) {
    let calls = commitHookCalls(in: try String(contentsOf: file, encoding: .utf8))
    guard calls > 0 else { continue }
    if relativePath(of: file) == "Sources/CerebryteStorage/Connection.swift" {
      installs += calls
    } else {
      Issue.record("\(relativePath(of: file)) installs a commit hook")
    }
  }
  #expect(installs > 0, "found no commit hook in Sources/CerebryteStorage/Connection.swift")
  #expect(commitHookCalls(in: "sqlite3_commit_hook (db, nil, nil)\nsqlite3_rollback_hook(db, nil, nil)") == 1)
}

@Test(.timeLimit(.minutes(1))) func theGuardsFindEveryFormOfTheImportAndTheCall() {
  let imports = """
    @_spi(Testing) import CerebryteStorage
    @_spi( Testing ) @testable import CerebryteStorage
    @testable @_spi(Testing) import CerebryteStorage
    @_spi(Testing)
    import CerebryteStorage
    """
  #expect(testingSPIImports(in: imports) == 4)
  #expect(testingSPIImports(in: "import CerebryteStorage\n@testable import CerebryteStorage") == 0)

  let calls = """
    try connection.execute(built: sql)
    try connection.execute( built : sql)
    let run = connection.execute(built:)
    """
  #expect(builtSQLCalls(in: calls) == 3)
  #expect(builtSQLCalls(in: #"try connection.execute("SELECT 1")"#) == 0)
}

// Both count a match in a comment or string too, so the guards fail closed.

private func testingSPIImports(in source: String) -> Int {
  source.matches(of: /@_spi\s*\(\s*Testing\s*\)(?:\s|@\w+)*import\b/).count
}

private func commitHookCalls(in source: String) -> Int {
  source.matches(of: /sqlite3_commit_hook\b/).count
}

private func builtSQLCalls(in source: String) -> Int {
  source.matches(of: /execute\s*\(\s*built\s*:/).count
}

private func swiftFiles(under directories: [String]) throws -> [URL] {
  try directories.flatMap { directory in
    try #require(
      FileManager.default.enumerator(
        at: packageDirectory.appendingPathComponent(directory), includingPropertiesForKeys: nil)
    )
    .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
  }
}

private func relativePath(of file: URL) -> String {
  String(file.standardizedFileURL.path.dropFirst(packageDirectory.standardizedFileURL.path.count + 1))
}

private func isUnder(_ file: URL, _ directory: String) -> Bool {
  relativePath(of: file).hasPrefix(directory + "/")
}

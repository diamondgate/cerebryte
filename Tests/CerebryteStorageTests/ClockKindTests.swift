import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A node judges by its guard's guarded time and signs at its raw time (docs/spec/time.md, "Two clocks"). Verifiers
// take a `VerifyingClock` and signers a `SigningClock`, so handing a verifier the raw clock, or a signer the guarded
// one, does not compile. These hold the two kinds apart, and read the package's sources so that no node gets a clock
// of either kind any other way.

@Test(.timeLimit(.minutes(1))) func theRawClockIsNoVerifyingClockAndTheGuardedClockIsNoSigningClock() throws {
  let clockGuard = try NodeClocks.worker(following: ManualClock(Fleet.start)).clockGuard(
    on: try inMemoryCoordinatorDatabase())
  let raw: Any = clockGuard.rawClock
  let guarded: Any = clockGuard.clock
  let system: Any = SystemWallClock()
  #expect(raw is any SigningClock)
  #expect(!(raw is any VerifyingClock))
  #expect(guarded is any VerifyingClock)
  #expect(!(guarded is any SigningClock))
  #expect(!(system is any VerifyingClock))
  #expect(!(system is any SigningClock))
}

private let packageDirectory = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The sources the coordinator and a worker are built from, beyond the libraries a client shares.
private let nodeSourceDirectories = [
  "Sources/CerebryteCoordinator", "Sources/CerebryteQueue", "Sources/CerebryteStorage",
  "Sources/CerebryteWorker",
  "Sources/cerebryte-coordinator", "Sources/cerebryte-worker",
]

/// The only clocks of either kind node sources declare: the guard's two, and the fixed time a restore re-verifies
/// rosters at, with the node stopped, applying no clock rule.
private let declaredInNodeSources: Set<String> = [
  "CerebryteStorage/ClockGuard.swift GuardedClock", "CerebryteStorage/ClockGuard.swift RawClock",
  "CerebryteStorage/RosterStore.swift FixedWallClock",
]

@Test(.timeLimit(.minutes(1))) func noNodeSourceGetsAVerifyingOrSigningClockButFromItsGuard() throws {
  var declared: Set<String> = []
  var files = 0
  for directory in nodeSourceDirectories {
    for file in try swiftFiles(under: directory) {
      files += 1
      let source = try String(contentsOf: file, encoding: .utf8)
      let path = relativePath(of: file)
      if unguardedClockUses(in: source) > 0 { Issue.record("\(path) uses the unguarded system clock") }
      for name in clockKindDeclarations(in: source) {
        declared.insert("\(path.dropFirst("Sources/".count)) \(name)")
      }
    }
  }
  #expect(files > 40, "found only \(files) node sources under \(packageDirectory.path)")
  #expect(declared == declaredInNodeSources)
}

@Test(.timeLimit(.minutes(1))) func theClockGuardsFindEveryFormOfTheUseAndTheDeclaration() {
  let uses = """
    let clock = UnguardedSystemClock()
    let kind: UnguardedSystemClock.Type = UnguardedSystemClock .self
    """
  #expect(unguardedClockUses(in: uses) == 3)
  #expect(unguardedClockUses(in: "let clock = SystemWallClock()") == 0)

  let declarations = """
    struct A: VerifyingClock {
    private final class B: Sendable, SigningClock {
    extension C: VerifyingClock, SigningClock {}
    struct D<Clock: VerifyingClock> {
    enum E: WallClock {
    """
  #expect(clockKindDeclarations(in: declarations) == ["A", "B", "C", "D"])
}

// Both count a match in a comment or string too, so the guards fail closed.

private func unguardedClockUses(in source: String) -> Int {
  source.matches(of: /\bUnguardedSystemClock\b/.wordBoundaryKind(.simple)).count
}

private func clockKindDeclarations(in source: String) -> [String] {
  source.matches(
    of: /\b(?:struct|class|enum|actor|extension)\s+(\w+)[^{]*\b(?:VerifyingClock|SigningClock)\b[^{]*\{/
      .wordBoundaryKind(.simple)
  ).map { String($0.1) }
}

private func swiftFiles(under directory: String) throws -> [URL] {
  try #require(
    FileManager.default.enumerator(
      at: packageDirectory.appendingPathComponent(directory), includingPropertiesForKeys: nil)
  )
  .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
}

private func relativePath(of file: URL) -> String {
  String(file.standardizedFileURL.path.dropFirst(packageDirectory.standardizedFileURL.path.count + 1))
}

import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

// A node judges by its guard's guarded time and signs at its raw time (docs/spec/time.md, "Two clocks"). Verifiers
// take a `VerifyingClock` and signers a `SigningClock`, so handing a verifier the raw clock, or a signer the guarded
// one, does not compile. These hold the two kinds apart, and read every source in the package so that no node gets
// a clock of either kind any other way.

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

/// The raw clock a node's migrations, snapshots and logs are stamped with is no `VerifyingClock` either, even when
/// the clock under it is one, as a test's is.
@Test(.timeLimit(.minutes(1))) func theNodeClocksSystemClockIsNoVerifyingClock() throws {
  let machine: Any = NodeClocks.machine(settings: .defaults, markWriteInterval: .seconds(15)).system
  let following: Any = NodeClocks.worker(following: ManualClock(Fleet.start)).system
  let offset: Any = try NodeClocks.machine(
    settings: .defaults, markWriteInterval: .seconds(15), systemClockOffsetSeconds: 0,
    inStateDirectory: TemporaryDirectory().path
  ).system
  #expect(!(machine is any VerifyingClock))
  #expect(!(offset is any VerifyingClock))
  #expect(!(following is any VerifyingClock))
  #expect(following is any SigningClock)
}

private let packageDirectory = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// Every library and executable is read, so a new one is held to the rule until it is listed here. Only the test
/// support is left out: no library or executable imports it, which ``noSourceButTheTestSupportImportsIt()`` holds.
private let testSupportDirectory = "Sources/CerebryteTestSupport"

/// Where the unguarded system clock may be used: the clients' executables, which no node links, besides its
/// declaration.
private let unguardedClockUsers: Set<String> = [
  "Sources/CerebryteProtocol/ReplayStore.swift", "Sources/cerebryte", "Sources/cerebryte-dev",
]

/// Every clock of either kind the sources declare, and why each is safe on a node:
/// - the two kinds themselves;
/// - the guard's two, guarded and raw time;
/// - the unguarded system clock, for clients, which no node source uses;
/// - three private clocks stopped at one second, which judge no object's freshness against the present: the
///   fixed time a restore re-verifies stored rosters at, with the node stopped; the time a saved enrollment's
///   authority prekey was issued at, re-read only to check its signature; and the second a job's result was
///   signed at, which a client checks it by.
private let declaredInSources: Set<String> = [
  "CerebryteProtocol/ReplayStore.swift VerifyingClock", "CerebryteProtocol/ReplayStore.swift SigningClock",
  "CerebryteStorage/ClockGuard.swift GuardedClock", "CerebryteStorage/ClockGuard.swift RawClock",
  "CerebryteProtocol/ReplayStore.swift UnguardedSystemClock",
  "CerebryteStorage/RosterStore.swift FixedWallClock",
  "CerebryteEnrollment/SavedEnrollment.swift IssuedAtClock",
  "CerebryteClient/ResultCheck.swift SignedAt",
]

@Test(.timeLimit(.minutes(1))) func noSourceGetsAVerifyingOrSigningClockButThoseListed() throws {
  var declared: Set<String> = []
  var files = 0
  for file in try swiftFiles(under: "Sources") where !relativePath(of: file).hasPrefix(testSupportDirectory) {
    files += 1
    let found = findings(in: try String(contentsOf: file, encoding: .utf8), at: relativePath(of: file))
    declared.formUnion(found.declared)
    for issue in found.issues { Issue.record("\(issue)") }
  }
  #expect(files > 150, "found only \(files) sources under \(packageDirectory.path)")
  #expect(declared == declaredInSources)
}

/// The package builds executables alone, so no other package can link its libraries, let alone declare a clock of
/// either kind for them: the scan of its own sources is the whole of what could.
@Test(.timeLimit(.minutes(1))) func noLibraryIsAProductOfThePackage() throws {
  let manifest = try String(
    contentsOf: packageDirectory.appendingPathComponent("Package.swift"), encoding: .utf8)
  #expect(manifest.matches(of: /\.library\s*\(/).isEmpty)
  #expect(!manifest.matches(of: /\.executable\s*\(/).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func noSourceButTheTestSupportImportsIt() throws {
  for file in try swiftFiles(under: "Sources") where !relativePath(of: file).hasPrefix(testSupportDirectory) {
    let source = try String(contentsOf: file, encoding: .utf8)
    if !source.matches(of: /\bCerebryteTestSupport\b/.wordBoundaryKind(.simple)).isEmpty {
      Issue.record("\(relativePath(of: file)) names the test support")
    }
  }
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
    protocol F: VerifyingClock {}
    public typealias G = VerifyingClock
    typealias H = WallClock & SigningClock
    extension I: @retroactive SigningClock {}
    typealias J = GuardedClock
    struct P: `VerifyingClock` {}
    """
  #expect(clockKindDeclarations(in: declarations) == ["A", "B", "C", "D", "F", "G", "H", "I", "P"])
  #expect(unaccountedKindMentions(in: declarations) == 0)

  let split = """
    typealias K =
      VerifyingClock
    typealias L = WallClock &
      SigningClock
    struct M:
      VerifyingClock {
    """
  #expect(clockKindDeclarations(in: split) == ["K", "L", "M"])
  #expect(unaccountedKindMentions(in: split) == 0)
  #expect(
    unaccountedKindMentions(in: "func f(clock: any VerifyingClock & SigningClock, other: some SigningClock)")
      == 0)
  #expect(unaccountedKindMentions(in: "/// It is no ``SigningClock``.") == 0)
  // A form no pattern reads leaves its mention unaccounted, so the scan fails closed.
  #expect(unaccountedKindMentions(in: "typealias N = (VerifyingClock)") == 1)
  #expect(unaccountedKindMentions(in: "struct O: // {\n  VerifyingClock {}") == 1)
  #expect(unaccountedKindMentions(in: "struct O: // { any\n  VerifyingClock {}") == 1)
  #expect(isWithin("Sources/cerebryte/Environment.swift", "Sources/cerebryte"))
  #expect(!isWithin("Sources/cerebryte-worker/Run.swift", "Sources/cerebryte"))
}

/// A release build cannot offset a node's clock: every source that names the development offset does so inside an
/// `#if DEBUG` block, which only a debug build compiles.
@Test(.timeLimit(.minutes(1))) func onlyADebugBuildCanOffsetTheSystemClock() throws {
  var named: Set<String> = []
  for file in try swiftFiles(under: "Sources") {
    let source = try String(contentsOf: file, encoding: .utf8)
    guard namesTheClockOffset(source) else { continue }
    named.insert(relativePath(of: file))
    for line in clockOffsetMentionsOutsideDebug(in: source) {
      Issue.record("\(relativePath(of: file)):\(line) names the clock offset outside #if DEBUG")
    }
  }
  #expect(
    named.isSuperset(of: [
      "Sources/CerebryteStorage/SystemClockOffset.swift",
      "Sources/CerebryteStorage/SystemClockOffsetFile.swift",
      "Sources/cerebryte-coordinator/CoordinatorCommand.swift",
      "Sources/cerebryte-worker/WorkerCommand.swift",
    ]))
}

@Test(.timeLimit(.minutes(1))) func theDebugScanFindsEveryMentionOutsideADebugBlock() {
  let source = """
    let a = 1
    #if DEBUG
      let b = systemClockOffsetSeconds
      #if os(macOS)
        let c = OffsetSystemClock()
      #endif
    #else
      let d = SystemClockOffsetRefusal.self
    #endif
    let e = "--clock-offset-seconds"
    #if !DEBUG
      let f = systemClockOffsetSeconds
    #endif
    #if DEBUG && os(macOS)
      let g = systemClockOffsetSeconds
    #endif
    #if DEBUG // a comment
      let h = systemClockOffsetSeconds
    #elseif os(Linux)
      let i = systemClockOffsetSeconds
    #endif
    let j = "--clock-offset-warning-seconds"
    let k = "--clock-offset-file"
    """
  #expect(clockOffsetMentionsOutsideDebug(in: source) == [8, 10, 12, 15, 20, 23])
}

/// Whether `text` names the development clock offset: its option, or the library's declarations.
private func namesTheClockOffset(_ text: some StringProtocol) -> Bool {
  [
    "SystemClockOffset", "systemClockOffset", "OffsetSystemClock", "clock-offset-seconds",
    "clock-offset-file",
    "ClockOffsetFile",
  ].contains {
    text.contains($0)
  }
}

/// The lines, numbered from 1, that name the clock offset where a release build would compile them: outside every
/// branch whose condition is `DEBUG` alone.
private func clockOffsetMentionsOutsideDebug(in source: String) -> [Int] {
  var branchIsDebug: [Bool] = []
  var lines: [Int] = []
  for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
    let code = line.split(separator: "//", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
    let words = code.split(whereSeparator: \.isWhitespace)
    switch words.first {
    case "#if": branchIsDebug.append(words.dropFirst() == ["DEBUG"])
    case "#elseif", "#else": if !branchIsDebug.isEmpty { branchIsDebug[branchIsDebug.count - 1] = false }
    case "#endif": _ = branchIsDebug.popLast()
    default:
      if namesTheClockOffset(line), !branchIsDebug.contains(true) {
        lines.append(index + 1)
      }
    }
  }
  return lines
}

/// What one source at `path` declares, as `declaredInSources` lists it, and what it does that the rule refuses. The
/// clock kinds are scanned for in the source as it is and in its code alone, and what either finds counts.
private func findings(in source: String, at path: String) -> (declared: Set<String>, issues: [String]) {
  var issues: [String] = []
  if unguardedClockUses(in: source) > 0, !unguardedClockUsers.contains(where: { isWithin(path, $0) }) {
    issues.append("\(path) uses the unguarded system clock")
  }
  // Every pattern below needs a kind's name, and `codeOnly` only blanks, so a source with neither has nothing to
  // find. Looked for first, as the patterns take seconds over all the sources.
  guard source.contains("VerifyingClock") || source.contains("SigningClock") else { return ([], issues) }
  let code = codeOnly(source)
  if unaccountedKindMentions(in: source) > 0 || unaccountedKindMentions(in: code) > 0 {
    issues.append("\(path) names a clock kind outside any form the scan reads")
  }
  let names = clockKindDeclarations(in: source) + clockKindDeclarations(in: code)
  return (Set(names.map { "\(path.dropFirst("Sources/".count)) \($0)" }), issues)
}

/// The rule each source is held to: a node source refused for either use, and a client's for neither.
@Test(.timeLimit(.minutes(1))) func eachSourceIsHeldToTheRule() {
  let node = "Sources/CerebryteWorker/Run.swift"
  #expect(findings(in: "let clock = UnguardedSystemClock()", at: node).issues.count == 1)
  #expect(
    findings(in: "let clock = UnguardedSystemClock()", at: "Sources/cerebryte/Run.swift").issues.isEmpty)
  #expect(findings(in: "typealias N = (VerifyingClock)", at: node).issues.count == 1)
  #expect(findings(in: "struct A: VerifyingClock {}", at: node) == (["CerebryteWorker/Run.swift A"], []))

  // A comment or string parts no declaration's words, nor lends one an existential's `any`.
  let judge: Set = ["CerebryteWorker/Run.swift ZZJudge"]
  let lineComment = "struct ZZJudge: // { any\n  VerifyingClock { func now() -> Date { Date() } }"
  #expect(findings(in: lineComment, at: node).declared == judge)
  #expect(findings(in: "struct ZZJudge: /* { any */ VerifyingClock {}", at: node).declared == judge)
  let afterString = "let url = \"https://example.com\"; struct ZZJudge: /* { */ VerifyingClock {}"
  #expect(findings(in: afterString, at: node).declared == judge)
  // A raw string the code reading takes for an ordinary one hides what follows it, which the source's own scan sees.
  let afterRawString = "let slash = #\"\\\"#; struct ZZJudge: VerifyingClock {}; let end = \"\""
  #expect(findings(in: afterRawString, at: node).declared == judge)
  let unreadAfterRawString = "let slash = #\"\\\"#; typealias N = (VerifyingClock); let end = \"\""
  #expect(findings(in: unreadAfterRawString, at: node).issues.count == 1)
}

@Test(.timeLimit(.minutes(1))) func theCodeReadingBlanksCommentsAndStringsButNotInterpolations() {
  let source = "let a = \"x // \\(b(\"c\")) d\" /* e /* f */ g */ h // i\nj \"k \\\" // l\" m"
  let code = codeOnly(source)
  #expect(code.split(whereSeparator: \.isWhitespace) == ["let", "a", "=", "b(", "))", "h", "j", "m"])
  #expect(code.count == source.count)
  #expect(code.filter(\.isNewline).count == 1)
  let multiline = "let s = \"\"\"\n  \"struct Z: VerifyingClock {\n  \"\"\"\nn"
  #expect(codeOnly(multiline).split(whereSeparator: \.isWhitespace) == ["let", "s", "=", "n"])
  #expect(codeOnly(multiline).filter(\.isNewline).count == 3)
}

// The patterns count a match in a comment or string too, so the guards fail closed.

private func unguardedClockUses(in source: String) -> Int {
  source.matches(of: /\bUnguardedSystemClock\b/.wordBoundaryKind(.simple)).count
}

/// Types and protocols that conform or refine, aliases that name either kind, and the kinds' own definitions. Any
/// whitespace, line breaks included, may part their words.
private func clockKindDeclaration() -> Regex<(Substring, Substring?, Substring?, Substring?)> {
  /\b(?:struct|class|enum|actor|extension|protocol)\s+(\w+)[^{]*\b(?:VerifyingClock|SigningClock)\b[^{]*\{|\btypealias\s+(\w+)\s*(?:<[^>]*>)?\s*=\s*(?:[\w.]+\s*&\s*)*(?:VerifyingClock|SigningClock)\b|\bprotocol\s+(VerifyingClock|SigningClock)\b/
    .wordBoundaryKind(.simple)
}

/// The names `clockKindDeclaration()` finds, in the order they appear.
private func clockKindDeclarations(in source: String) -> [String] {
  source.matches(of: clockKindDeclaration()).compactMap { match in
    (match.1 ?? match.2 ?? match.3).map(String.init)
  }
}

/// The mentions of either kind that are none of: within a declaration `clockKindDeclaration()` finds, an existential
/// (`any` or `some`, which nothing can conform to, on the mention's line), or a documentation reference. Any other
/// form, one the patterns do not read, is counted, so the scan fails closed.
private func unaccountedKindMentions(in source: String) -> Int {
  let declarations = source.matches(of: clockKindDeclaration()).map(\.range)
  let others = source.matches(
    of: /\b(?:any|some)[ \t]+[\w.]+(?:[ \t]*&[ \t]*[\w.]+)*|``\w+``/.wordBoundaryKind(.simple)
  )
  .map(\.range)
  let accounted = declarations + others
  return source.matches(of: /\b(?:VerifyingClock|SigningClock)\b/.wordBoundaryKind(.simple)).filter {
    mention in
    !accounted.contains { $0.contains(mention.range.lowerBound) }
  }.count
}

/// `source` with the text of its comments and string literals blanked, its line breaks kept, and the code of its
/// string interpolations left as it is, so that no comment or string parts a declaration's words. Raw strings and
/// regex literals are read as code, or as the strings their quotes open: what that hides, the scan of the source as
/// it is still reads.
private func codeOnly(_ source: String) -> String {
  let characters = Array(source)
  var code = characters
  var contexts: [LexicalContext] = [.code(parentheses: 0)]
  var index = 0
  while index < characters.count {
    let next = lexeme(of: characters, at: index, within: contexts.last ?? .code(parentheses: 0))
    let end = min(index + next.length, characters.count)
    if next.isText {
      for position in index..<end where !characters[position].isNewline { code[position] = " " }
    }
    switch next.change {
    case .stay: break
    case .open(let context): contexts.append(context)
    case .close: if contexts.count > 1 { contexts.removeLast() }
    case .become(let context): contexts[contexts.count - 1] = context
    }
    index = end
  }
  return String(code)
}

/// Where a lexeme sits: in code, counting the parentheses an interpolation's code opens; in a string, closed by
/// its count of quotes; or in a block comment, which nests.
private enum LexicalContext {
  case code(parentheses: Int)
  case string(quotes: Int)
  case blockComment
}

private enum ContextChange {
  case stay
  case open(LexicalContext)
  case close
  case become(LexicalContext)
}

/// The lexeme at `index`: its length, whether it is comment or string text, and how it changes the context.
private func lexeme(of characters: [Character], at index: Int, within context: LexicalContext) -> (
  length: Int, isText: Bool, change: ContextChange
) {
  let rest = characters[index...]
  switch context {
  case .code(let parentheses):
    if rest.starts(with: "//") {
      return ((rest.firstIndex(where: \.isNewline) ?? characters.count) - index, true, .stay)
    }
    if rest.starts(with: "/*") { return (2, true, .open(.blockComment)) }
    if rest.starts(with: "\"\"\"") { return (3, true, .open(.string(quotes: 3))) }
    if rest.starts(with: "\"") { return (1, true, .open(.string(quotes: 1))) }
    if rest.starts(with: "(") { return (1, false, .become(.code(parentheses: parentheses + 1))) }
    if rest.starts(with: ")") {
      return (1, false, parentheses > 0 ? .become(.code(parentheses: parentheses - 1)) : .close)
    }
    return (1, false, .stay)
  case .string(let quotes):
    if rest.starts(with: "\\(") { return (2, true, .open(.code(parentheses: 0))) }
    if rest.starts(with: "\\") { return (2, true, .stay) }
    if rest.starts(with: String(repeating: "\"", count: quotes)) { return (quotes, true, .close) }
    return (1, true, .stay)
  case .blockComment:
    if rest.starts(with: "/*") { return (2, true, .open(.blockComment)) }
    if rest.starts(with: "*/") { return (2, true, .close) }
    return (1, true, .stay)
  }
}

/// Whether `path` is the file `entry`, or within the directory `entry`.
private func isWithin(_ path: String, _ entry: String) -> Bool {
  path == entry || path.hasPrefix(entry + "/")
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

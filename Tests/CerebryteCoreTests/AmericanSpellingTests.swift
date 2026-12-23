import Foundation
import Testing

// The project spells in American English, wire values included: once engines of different versions talk to each
// other, renaming a value is a compatibility step. These fail on the British spellings the engine once used, in
// everything it ships and documents. The spellings, the exceptions and the self-check cases are in
// scripts/spelling-rules.json, which scripts/spelling_guard.py reads too; CI runs that one on every pull request,
// docs-only ones included.

private let packageDirectory = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

@Test(.timeLimit(.minutes(1))) func nothingTheEngineShipsOrDocumentsUsesBritishSpelling() throws {
  let rules = try SpellingRules.load()
  let files = try checkedFiles(rules)
  var used = Set<Int>()
  for file in files {
    let path = relativePath(of: file)
    let text = try #require(String(data: try Data(contentsOf: file), encoding: .utf8), "\(path) is not UTF-8")
    for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      for word in rules.britishWords(in: String(line), at: path, used: { used.insert($0) }) {
        Issue.record("\(path):\(number + 1): \(word)")
      }
    }
  }
  #expect(files.count > rules.minimumFiles, "found only \(files.count) files under \(packageDirectory.path)")
  for index in rules.exceptions.indices where !used.contains(index) {
    Issue.record("exception \(index) matches nothing any longer; remove it")
  }
}

@Test(.timeLimit(.minutes(1))) func theGuardFindsEverySpellingAndTheExceptionsHideNothingElse() throws {
  let rules = try SpellingRules.load()
  for check in rules.selfCheck {
    #expect(rules.britishWords(in: check.line, at: check.path) == check.words, "\(check.path): \(check.line)")
  }
  let found = rules.selfCheck.flatMap(\.words).joined(separator: " ").lowercased()
  for stem in rules.stems {
    #expect(found.contains(stem), "no self-check case finds \(stem)")
  }
}

/// scripts/spelling-rules.json, compiled.
private struct SpellingRules {
  struct Exception {
    let path: String?
    let pattern: Regex<AnyRegexOutput>
  }

  struct SelfCheck: Decodable {
    let path: String
    let line: String
    let words: [String]
  }

  private struct File: Decodable {
    struct Spelling: Decodable {
      let stem: String
      let pattern: String
    }

    struct Exception: Decodable {
      let path: String?
      let pattern: String
    }

    let checkedPaths: [String]
    let minimumFiles: Int
    let spellings: [Spelling]
    let exceptions: [Exception]
    let selfCheck: [SelfCheck]
  }

  let checkedPaths: [String]
  let minimumFiles: Int
  /// What each spelling starts with, lowercased: a line holding none needs no closer look.
  let stems: [String]
  /// Every spelling, without the rest of its word: a pattern for the whole word backtracks too far on the long
  /// base64 lines of the vectors.
  let spelling: Regex<AnyRegexOutput>
  let exceptions: [Exception]
  let selfCheck: [SelfCheck]

  static func load() throws -> SpellingRules {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let file = try decoder.decode(
      File.self,
      from: Data(contentsOf: packageDirectory.appendingPathComponent("scripts/spelling-rules.json")))
    // Simple word boundaries, as Python's: Swift's default Unicode ones would read `x.Task` as one word.
    return SpellingRules(
      checkedPaths: file.checkedPaths, minimumFiles: file.minimumFiles, stems: file.spellings.map(\.stem),
      spelling: try Regex(file.spellings.map(\.pattern).joined(separator: "|")).ignoresCase(),
      exceptions: try file.exceptions.map {
        Exception(path: $0.path, pattern: try Regex($0.pattern).wordBoundaryKind(.simple))
      },
      selfCheck: file.selfCheck)
  }

  /// The words of `line`, in the file at `path`, that hold a British spelling, once each exception that applies
  /// there is blanked out; `used` gets the index of each exception that blanked something.
  func britishWords(in line: String, at path: String, used: (Int) -> Void = { _ in }) -> [String] {
    let lowered = line.lowercased()
    guard stems.contains(where: { lowered.contains($0) }) else { return [] }
    var text = line
    for (index, exception) in exceptions.enumerated() where exception.path == nil || exception.path == path {
      let ranges = text.ranges(of: exception.pattern)
      if !ranges.isEmpty { used(index) }
      for range in ranges.reversed() {
        text.replaceSubrange(range, with: String(repeating: " ", count: text[range].count))
      }
    }
    var words: [Range<String.Index>] = []
    for match in text.matches(of: spelling) {
      let word = wordRange(around: match.range, in: text)
      if words.last != word { words.append(word) }
    }
    return words.map { String(text[$0]) }
  }
}

/// `range` widened to the whole identifier or word it lies in.
private func wordRange(around range: Range<String.Index>, in text: String) -> Range<String.Index> {
  func isWordCharacter(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "_"
  }
  var start = range.lowerBound
  while start > text.startIndex, isWordCharacter(text[text.index(before: start)]) {
    start = text.index(before: start)
  }
  var end = range.upperBound
  while end < text.endIndex, isWordCharacter(text[end]) { end = text.index(after: end) }
  return start..<end
}

private func checkedFiles(_ rules: SpellingRules) throws -> [URL] {
  try rules.checkedPaths.flatMap { name -> [URL] in
    let url = packageDirectory.appendingPathComponent(name)
    var isDirectory: ObjCBool = false
    try #require(
      FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), "\(name) is missing")
    guard isDirectory.boolValue else { return [url] }
    return try #require(
      FileManager.default.enumerator(
        at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
    )
    .compactMap { $0 as? URL }
    .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
  }
}

private func relativePath(of file: URL) -> String {
  String(file.standardizedFileURL.path.dropFirst(packageDirectory.standardizedFileURL.path.count + 1))
}

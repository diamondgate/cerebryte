import Foundation
import Testing

// The project spells in American English, wire values included: once engines of different versions talk to each
// other, renaming a value is a compatibility step. These fail on the British spellings the engine once used, in
// everything it ships and documents.

private let packageDirectory = URL(fileURLWithPath: #filePath)
  .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private let checkedPaths = [
  "Sources", "Plugins", "docs", "spec", "Package.swift", "README.md", "CONTRIBUTING.md",
]

/// What every British spelling starts with, lowercased: a line holding none needs no closer look.
private let britishStems = [
  "cancell", "catalogu", "labell", "authoris", "honour", "artefact", "acknowledgement", "misspelt",
]

// Computed, since a regex is not Sendable.

/// A British spelling, without the rest of its word: a pattern for the whole word backtracks too far on the
/// long base64 lines of the vectors.
private var britishSpelling: Regex<Substring> {
  /(?i)cancell(?:ed|ing|ers?)|catalogu|labell(?:ed|ing)|authoris|honour|artefact|acknowledgement|misspelt/
}

/// Names others own, which keep their spelling. `path` nil means anywhere.
private struct Exception {
  let path: String?
  let pattern: Regex<Substring>
}

private var exceptions: [Exception] {
  [
    // Swift's own cancellation check, on a task and on a task group.
    Exception(path: nil, pattern: /\bTask\.isCancelled\b/),
    Exception(path: nil, pattern: /\bgroup\.isCancelled\b/),
    // A word of the BIP-39 list, which fingerprints encode with; changing it would change every fingerprint.
    Exception(path: "Sources/CerebryteEnrollment/FingerprintWords.swift", pattern: /\bartefact\b/),
  ]
}

@Test(.timeLimit(.minutes(1))) func nothingTheEngineShipsOrDocumentsUsesBritishSpelling() throws {
  let files = try checkedFiles()
  var used = Array(repeating: false, count: exceptions.count)
  for file in files {
    let path = relativePath(of: file)
    let text = try #require(String(data: try Data(contentsOf: file), encoding: .utf8), "\(path) is not UTF-8")
    for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let found = britishSpellings(in: String(line), at: path) { used[$0] = true }
      for word in found {
        Issue.record("\(path):\(number + 1): \(word)")
      }
    }
  }
  #expect(files.count > 250, "found only \(files.count) files under \(packageDirectory.path)")
  for (index, wasUsed) in used.enumerated() where !wasUsed {
    Issue.record("exception \(index) matches nothing any longer; remove it")
  }
}

@Test(.timeLimit(.minutes(1))) func theGuardFindsEverySpellingAndTheExceptionsHideNothingElse() {
  let british = [
    "cancelled", "Cancelled", "CANCELLED", "uncancelled", "cancelling", "canceller", "cancellers",
    "cancelled_by_submitter", "neverRanCancelled", "cancelledCatalogue", "catalogue", "Catalogued",
    "cataloguing", "MetricCatalogue", "relabelled", "labelling", "authorised", "authorisation", "honour",
    "honoured", "artefact", "acknowledgement", "Acknowledgement", "startedWithoutAcknowledgement",
    "started_without_acknowledgement", "misspelt",
  ]
  for word in british {
    #expect(britishSpellings(in: "a \(word) b", at: "Sources/A.swift") == [word])
  }
  let american = """
    canceled canceling canceler catalog cataloged relabeled labeling authorized honored artifact acknowledgment \
    started_without_acknowledgment misspelled cancellation \
    CancellationError checkCancellation withTaskCancellationHandler Task.isCancelled group.isCancelled
    """
  #expect(britishSpellings(in: american, at: "Sources/A.swift").isEmpty)

  // An exception covers its own name and place only.
  for line in [
    "job.isCancelled", "isCancelled", "Task.isCancelledJob", "myTask.isCancelled", "taskgroup.isCancelled",
    "Task.isCancelled && cancelled",
  ] {
    #expect(!britishSpellings(in: line, at: "Sources/A.swift").isEmpty, "\(line)")
  }
  let words = "Sources/CerebryteEnrollment/FingerprintWords.swift"
  #expect(britishSpellings(in: "art artefact artist", at: words).isEmpty)
  #expect(britishSpellings(in: "art artefact artist", at: "Sources/Other.swift") == ["artefact"])
  #expect(britishSpellings(in: "artefacts", at: words) == ["artefacts"])
  #expect(britishSpellings(in: "artefact cancelled", at: words) == ["cancelled"])
}

/// The words of `line`, in the file at `path`, that hold a British spelling, once each exception that applies
/// there is blanked out; `used` gets the index of each exception that blanked something.
private func britishSpellings(in line: String, at path: String, used: (Int) -> Void = { _ in }) -> [String] {
  let lowered = line.lowercased()
  guard britishStems.contains(where: { lowered.contains($0) }) else { return [] }
  var text = line
  for (index, exception) in exceptions.enumerated() where exception.path == nil || exception.path == path {
    let ranges = text.ranges(of: exception.pattern)
    if !ranges.isEmpty { used(index) }
    for range in ranges.reversed() {
      text.replaceSubrange(range, with: String(repeating: " ", count: text[range].count))
    }
  }
  var words: [Range<String.Index>] = []
  for match in text.matches(of: britishSpelling) {
    let word = wordRange(around: match.range, in: text)
    if words.last != word { words.append(word) }
  }
  return words.map { String(text[$0]) }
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

private func checkedFiles() throws -> [URL] {
  try checkedPaths.flatMap { name -> [URL] in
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

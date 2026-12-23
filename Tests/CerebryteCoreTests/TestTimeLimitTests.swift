import Foundation
import Testing

/// Every test and suite in every test target is bounded, so a hang fails the run instead of stalling it.
/// Free-function tests have no suite to inherit from, so each carries the limit itself.
@Test(.timeLimit(.minutes(1))) func everyTestAndSuiteCarriesATimeLimit() throws {
  let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  let files = try #require(
    FileManager.default.enumerator(at: testsDirectory, includingPropertiesForKeys: nil)
  )
  .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
  var attributes = 0
  for file in files {
    let found = testAttributes(in: try String(contentsOf: file, encoding: .utf8))
    attributes += found.count
    for attribute in found where !attribute.isBounded {
      Issue.record(
        "\(file.lastPathComponent): \(attribute.text) lacks .timeLimit(.minutes(1)) as its first trait")
    }
  }
  #expect(attributes > 300, "found only \(attributes) test attributes under \(testsDirectory.path)")
}

@Test(.timeLimit(.minutes(1))) func theGuardFindsEveryFormOfTheAttributeOutsideCommentsAndStrings() {
  let unbounded = """
    @MainActor @Test func a() {}
    @available(macOS 26, *) @Test func b() {}
    @Testing.Test func c() {}
    @Testing.Suite struct S {}
    @Test(arguments: [1]) func d(x: Int) {}
    @Suite struct T {}
    """
  #expect(testAttributes(in: unbounded).map(\.isBounded) == Array(repeating: false, count: 6))

  let bounded = """
    @MainActor @Test(.timeLimit(.minutes(1))) func e() {}
    @Testing.Test(
      .timeLimit(.minutes(1)), arguments: [1]) func f(x: Int) {}
    @Suite(.timeLimit(.minutes(1))) struct U {}
    """
  #expect(testAttributes(in: bounded).map(\.isBounded) == [true, true, true])

  let ignored = #"""
    // @Test func g() {}
    /* @Test func h() {} /* nested @Suite */ */
    let source = "@Test func i() {}"
    let raw = #"@Test func j() {}"#
    @Tests func notTheAttribute() {}
    """#
  #expect(testAttributes(in: ignored).isEmpty)
}

private struct TestAttribute {
  /// The attribute and its argument list, whitespace removed.
  let text: String

  var isBounded: Bool { text.drop { $0 != "(" }.hasPrefix("(.timeLimit(.minutes(1))") }
}

/// Every test and suite attribute in `source`, wherever it stands, skipping comments and string literals.
private func testAttributes(in source: String) -> [TestAttribute] {
  let code = blankingCommentsAndStrings(in: source)
  return code.matches(of: /@(?:Testing\.)?(?:Test|Suite)\b/).map { match in
    let arguments = code[match.range.upperBound...].prefix(80).filter { !$0.isWhitespace }
    return TestAttribute(text: String(code[match.range]) + (arguments.first == "(" ? arguments : ""))
  }
}

/// `source` with comments and string literals replaced by spaces, so only code is searched.
private func blankingCommentsAndStrings(in source: String) -> String {
  var output = ""
  var rest = Substring(source)
  func blank(_ count: Int) {
    // Never `rest.count`, which walks all that is left of the file.
    output += String(repeating: " ", count: rest.prefix(count).count)
    rest = rest.dropFirst(count)
  }
  while let next = rest.first {
    if rest.hasPrefix("//") {
      blank(rest.prefix { $0 != "\n" }.count)
    } else if rest.hasPrefix("/*") {
      var depth = 0
      repeat {
        if rest.hasPrefix("/*") {
          depth += 1
          blank(2)
        } else if rest.hasPrefix("*/") {
          depth -= 1
          blank(2)
        } else {
          blank(1)
        }
      } while depth > 0 && !rest.isEmpty
    } else if let (opening, closing, isRaw) = stringDelimiters(at: rest) {
      blank(opening)
      while !rest.isEmpty && !rest.hasPrefix(closing) { blank(!isRaw && rest.hasPrefix("\\") ? 2 : 1) }
      blank(closing.count)
    } else {
      output.append(next)
      rest = rest.dropFirst()
    }
  }
  return output
}

/// The length of the string literal opening at the start of `text`, its closing delimiter, and whether it is
/// raw (no escapes); nil if no string literal starts there.
private func stringDelimiters(at text: Substring) -> (opening: Int, closing: String, isRaw: Bool)? {
  let hashes = text.prefix { $0 == "#" }.count
  let afterHashes = text.dropFirst(hashes)
  let quotes = afterHashes.hasPrefix("\"\"\"") ? 3 : afterHashes.hasPrefix("\"") ? 1 : 0
  guard quotes > 0 else { return nil }
  return (
    hashes + quotes, String(repeating: "\"", count: quotes) + String(repeating: "#", count: hashes),
    hashes > 0
  )
}

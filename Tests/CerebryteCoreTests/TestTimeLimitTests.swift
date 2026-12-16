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
    let source = try String(contentsOf: file, encoding: .utf8)
    for match in source.matches(of: /(?m)^[ \t]*@(Test|Suite)\b/) {
      attributes += 1
      let attribute = source[match.range.lowerBound...].prefix(80).filter { !$0.isWhitespace }
      #expect(
        attribute.hasPrefix("@\(match.output.1)(.timeLimit(.minutes(1))"),
        "\(file.lastPathComponent): \(attribute.prefix(40)) lacks .timeLimit(.minutes(1)) as its first trait")
    }
  }
  #expect(attributes > 300, "found only \(attributes) test attributes under \(testsDirectory.path)")
}

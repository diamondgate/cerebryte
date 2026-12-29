import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

@Test(.timeLimit(.minutes(1))) func aRoutesFileListsItsRoutesInOrder() throws {
  let routes = try GatewayScene.routes
  #expect(routes.routes.map(\.name) == ["claude-opus", "local-small", "claude-haiku"])
  #expect(routes.routes.allSatisfy { $0.dialect == .anthropicMessages })
}

/// A routes file is refused for anything but the format it defines.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"routes":[]}"#, ModelRoutesError.empty),
    (
      #"{"routes":[{"name":"a","dialect":"anthropic-messages"},{"name":"a","dialect":"anthropic-messages"}]}"#,
      .duplicateName
    ),
    (#"{"routes":[{"name":"claude-*","dialect":"anthropic-messages"}]}"#, .invalidName),
    (#"{"routes":[{"name":"two words","dialect":"anthropic-messages"}]}"#, .invalidName),
    (#"{"routes":[{"name":"","dialect":"anthropic-messages"}]}"#, .invalidName),
    (#"{"routes":[{"name":"a","dialect":"openai-chat"}]}"#, .unknownDialect),
    (#"{"routes":[{"name":"a","dialect":"anthropic-messages","price":1}]}"#, .body(.unknownField)),
    (#"{"routes":[{"name":"a","dialect":"anthropic-messages"}],"upstream":"x"}"#, .body(.unknownField)),
    (#"{"routes":[{"name":"a","name":"b","dialect":"anthropic-messages"}]}"#, .body(.duplicateMemberName)),
    (#"{"routes":[{"name":"a"}]}"#, .body(.malformedBody)),
    (#"[]"#, .body(.malformedBody)),
  ] as [(String, ModelRoutesError)])
func aRoutesFileOutsideItsFormatIsRefused(file: String, refusal: ModelRoutesError) {
  #expect(throws: refusal) { try ModelRoutes(parsing: Data(file.utf8)) }
}

@Test(.timeLimit(.minutes(1))) func aRoutesFileThatCannotBeReadIsRefused() throws {
  let directory = try TemporaryDirectory()
  #expect(throws: ModelRoutesError.unreadable) { try ModelRoutes.load(from: directory.file("routes.json")) }
  try Data(GatewayScene.routesFile.utf8).write(to: URL(fileURLWithPath: directory.file("routes.json")))
  #expect(try ModelRoutes.load(from: directory.file("routes.json")) == GatewayScene.routes)
}

/// At most 64 routes: one more is refused, so a listing and the decisions it counts stay bounded.
@Test(.timeLimit(.minutes(1))) func aRoutesFileOfMoreThanItsMaximumIsRefused() throws {
  func file(_ count: Int) -> Data {
    let routes = (0..<count).map { #"{"name":"route-\#($0)","dialect":"anthropic-messages"}"# }
    return Data(#"{"routes":[\#(routes.joined(separator: ","))]}"#.utf8)
  }
  #expect(try ModelRoutes(parsing: file(ModelRoutes.maximumCount)).routes.count == 64)
  #expect(throws: ModelRoutesError.tooMany) { try ModelRoutes(parsing: file(ModelRoutes.maximumCount + 1)) }
  #expect(ModelRoutesError.tooMany.reason == "too_many_routes")
}

/// The gateway's API document bounds a listing as the routes file does: no more routes than a file may list, each
/// name a token without `*` and each dialect a token, by the document's pattern and longest length.
@Test(.timeLimit(.minutes(1))) func theAPIDocumentBoundsAListingAsTheRoutesFileDoes() throws {
  let text = try String(
    contentsOf: repositoryFile("Sources/CerebryteGatewayAPI/openapi.yaml"), encoding: .utf8)
  let (routes, name, dialect) = (
    property("routes", in: text), property("name", in: text), property("dialect", in: text)
  )
  #expect(routes["maxItems"] == "\(ModelRoutes.maximumCount)")
  func matches(_ schema: [String: String], _ value: String) throws -> Bool {
    let pattern = try NSRegularExpression(pattern: try #require(schema["pattern"]))
    let length = try #require(schema["maxLength"].flatMap { Int($0) })
    let range = NSRange(value.startIndex..., in: value)
    return value.count <= length && pattern.firstMatch(in: value, range: range)?.range == range
  }
  func accepted(_ name: String) -> Bool {
    let file = ["routes": [["name": name, "dialect": ModelDialect.anthropicMessages.rawValue]]]
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? ModelRoutes(parsing: try encoder.encode(file))) != nil
  }
  let names =
    (UInt8(0x20)...UInt8(0x7F)).map { String(UnicodeScalar($0)) } + [
      "é", "", String(repeating: "a", count: 255),
    ]
    + [String(repeating: "a", count: 256)]
  for value in names {
    #expect(try matches(name, value) == accepted(value), "\(value.unicodeScalars.map(\.value))")
  }
  for value in ModelDialect.allCases.map(\.rawValue) {
    #expect(try matches(dialect, value))
  }
  #expect(try !matches(dialect, "two words"))
}

/// The `key: value` lines directly under the schema property `name` of the gateway's document.
private func property(_ name: String, in text: String) -> [String: String] {
  let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  guard let start = lines.firstIndex(where: { $0 == "        \(name):" }) else { return [:] }
  var values: [String: String] = [:]
  for line in lines[(start + 1)...] {
    guard line.hasPrefix("          "), !line.hasPrefix("           ") else {
      if line.hasPrefix("           ") { continue }
      break
    }
    let pair = line.dropFirst(10).split(separator: ":", maxSplits: 1)
    guard pair.count == 2 else { continue }
    var value = pair[1].trimmingCharacters(in: .whitespaces)
    if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
      value = String(value.dropFirst().dropLast())
    }
    values[String(pair[0])] = value
  }
  return values
}

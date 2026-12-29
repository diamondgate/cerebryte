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

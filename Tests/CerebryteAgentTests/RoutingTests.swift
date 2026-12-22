import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func defaultsMatchSpec() {
  let config = RoutingConfig.defaults

  #expect(
    config.routes == [
      "default": Route(
        name: "default", provider: "anthropic", model: "claude-opus-5-6", effort: "medium", fallback: "quick"),
      "quick": Route(name: "quick", provider: "anthropic", model: "claude-haiku-5-5", effort: "low"),
    ])
  #expect(config.use == ["conversation": "default", "summary": "quick"])
}

@Test(.timeLimit(.minutes(1))) func missingRoutingFileGivesDefaults() throws {
  try withTemporaryDirectory { directory in
    let config = try RoutingConfig.load(at: "\(directory)/tui-models.json")
    #expect(config == .defaults)
  }
}

@Test(.timeLimit(.minutes(1))) func routingFileNamesRoutesByTheirKeys() throws {
  let config = try loaded(
    #"{"routes":{"default":{"provider":"anthropic","model":"claude-opus-5-6","effort":"medium","#
      + #""fallback":"quick"},"quick":{"provider":"anthropic","model":"claude-haiku-5-5","effort":"low"}},"#
      + #""use":{"conversation":"default","summary":"quick"}}"#)

  #expect(config == .defaults)
  let encoded = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
  #expect(try loaded(encoded) == config)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "", "[]", "{}", #"{"routes":{},"use":{}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"name":"b","provider":"p","model":"m","effort":"e"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"provider":"p","model":"","effort":"e"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m\n","effort":"e"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"summary":"a"}}"#,
  ])
func malformedRoutingFileIsRefused(text: String) {
  #expect {
    try loaded(text)
  } throws: { error in
    guard case .malformed(let reason) = error as? RoutingConfigError else { return false }
    return reason.count < 100
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [500, 30_000])
func routingFileRefusesDeepNesting(depth: Int) {
  let nested = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)

  #expect {
    try loaded(#"{"routes":{},"use":{},"extra":\#(nested)}"#)
  } throws: { error in
    guard case .malformed = error as? RoutingConfigError else { return false }
    return true
  }
}

@Test(.timeLimit(.minutes(1))) func routingFileIsBoundedInSize() {
  #expect(throws: RoutingConfigError.malformed("longer than 65536 bytes")) {
    try loaded(String(repeating: " ", count: (1 << 16) + 1))
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e","fallback":"b"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"conversation":"b"}}"#,
  ])
func unknownRouteRefused(text: String) {
  #expect(throws: RoutingConfigError.unknownRoute("b")) { try loaded(text) }
}

@Test(.timeLimit(.minutes(1)), arguments: ["a", "b"])
func fallbackCycleRefused(back: String) {
  let text =
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e","fallback":"b"},"#
    + #""b":{"provider":"p","model":"m","effort":"e","fallback":"\#(back)"}},"use":{"conversation":"a"}}"#

  #expect {
    try loaded(text)
  } throws: { error in
    guard case .fallbackCycle = error as? RoutingConfigError else { return false }
    return true
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [ProviderError.unreachable, .overloaded, .rateLimited, .noCredential])
func fallbackBeforeFirstEvent(error: ProviderError) async throws {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, error)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = router(primary, backup)

  #expect(try await events(of: router.stream(request, use: "conversation")) == answer)
  #expect(primary.requests.map(\.route.name) == ["first"])
  #expect(backup.requests.map(\.route.name) == ["second"])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [ProviderError.unauthorized, .badRequest("no"), .streamEnded])
func otherErrorsDoNotFallBack(error: ProviderError) async {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, error)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = router(primary, backup)

  await #expect(throws: error) { _ = try await events(of: router.stream(request, use: "conversation")) }
  #expect(backup.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func noFallbackAfterFirstEvent() async {
  let primary = ScriptedProvider(id: "primary", turns: [answer], failAfter: [0: (1, .unreachable)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = router(primary, backup)
  var received: [ModelEvent] = []

  await #expect(throws: ProviderError.unreachable) {
    for try await event in router.stream(request, use: "conversation") { received.append(event) }
  }
  #expect(received == [answer[0]])
  #expect(backup.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func lastRouteInTheChainRethrows() async {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, .unreachable)])
  let backup = ScriptedProvider(id: "backup", turns: [[]], failAfter: [0: (0, .overloaded)])
  let router = router(primary, backup)

  await #expect(throws: ProviderError.overloaded) {
    _ = try await events(of: router.stream(request, use: "conversation"))
  }
}

@Test(.timeLimit(.minutes(1))) func routeWithoutAProviderFallsBack() async throws {
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = Router(config: config, providers: ["backup": backup])

  #expect(try await events(of: router.stream(request, use: "conversation")) == answer)
}

@Test(.timeLimit(.minutes(1))) func switchConversationRoute() async throws {
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  var router = Router(config: config, providers: ["backup": backup])
  #expect(router.route(for: "conversation").name == "first")
  #expect(router.route(for: "unnamed use").name == "first")

  try router.switchConversationRoute(to: "second")

  #expect(router.route(for: "conversation").name == "second")
  #expect(try await events(of: router.stream(request, use: "conversation")) == answer)
  #expect(throws: RoutingConfigError.unknownRoute(String(repeating: "x", count: 64))) {
    try router.switchConversationRoute(to: String(repeating: "x", count: 1000))
  }
  #expect(router.route(for: "conversation").name == "second")
}

private let config = RoutingConfig(
  routes: [
    "first": Route(name: "first", provider: "primary", model: "m1", effort: "low", fallback: "second"),
    "second": Route(name: "second", provider: "backup", model: "m2", effort: "low"),
  ],
  use: ["conversation": "first"])

private let answer: [ModelEvent] = [.textDelta("hi"), .stop(.endTurn)]

private let request = ModelRequest(
  system: "", messages: [], tools: [], route: Route(name: "", provider: "", model: "", effort: ""))

private func router(_ primary: ScriptedProvider, _ backup: ScriptedProvider) -> Router {
  Router(config: config, providers: ["primary": primary, "backup": backup])
}

private func events(of stream: AsyncThrowingStream<ModelEvent, any Error>) async throws -> [ModelEvent] {
  var events: [ModelEvent] = []
  for try await event in stream { events.append(event) }
  return events
}

private func loaded(_ text: String) throws -> RoutingConfig {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/tui-models.json"
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    return try RoutingConfig.load(at: path)
  }
}

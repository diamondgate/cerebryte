import CerebryteAgent
import Foundation
import Synchronization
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
    let config = try RoutingConfig.load(
      at: "\(directory)/tui-models.json", providers: providerNames)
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

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"{"routes":{},"routes":{},"use":{}}"#,
    #"{"routes":{"a":{"provider":"p","provider":"anthropic","model":"m","effort":"e"}},"use":{"conversation":"a"}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"conversation":"a","conv\u0065rsation":"a"}}"#,
  ])
func duplicateKeyRefusesRoutingFile(text: String) {
  #expect(throws: RoutingConfigError.malformed("duplicate key")) { try loaded(text) }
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
  let router = try router(primary, backup)

  #expect(try await events(of: router.stream(request, use: "conversation")) == answer)
  #expect(primary.requests.map(\.route.name) == ["first"])
  #expect(backup.requests.map(\.route.name) == ["second"])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ProviderError.unauthorized, .badRequest("no"), .streamEnded,
    .budgetExhausted(budget: "device_day", resetsAt: Date(timeIntervalSince1970: 0)),
  ])
func otherErrorsDoNotFallBack(error: ProviderError) async throws {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, error)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = try router(primary, backup)

  await #expect(throws: error) { _ = try await events(of: router.stream(request, use: "conversation")) }
  #expect(backup.requests.isEmpty)
}

/// A request the gateway may have started is charged, so no other route starts a second one.
@Test(.timeLimit(.minutes(1))) func aRequestThatMayHaveStartedDoesNotFallBack() async throws {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, .outcomeUnknown)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = try router(primary, backup)

  await #expect(throws: ProviderError.outcomeUnknown) {
    _ = try await events(of: router.stream(request, use: "conversation"))
  }
  #expect(primary.requests.map(\.route.name) == ["first"])
  #expect(backup.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func noFallbackAfterFirstEvent() async throws {
  let primary = ScriptedProvider(id: "primary", turns: [answer], failAfter: [0: (1, .unreachable)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = try router(primary, backup)
  var received: [ModelEvent] = []

  await #expect(throws: ProviderError.unreachable) {
    for try await event in router.stream(request, use: "conversation") { received.append(event) }
  }
  #expect(received == [answer[0]])
  #expect(backup.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func lastRouteInTheChainRethrows() async throws {
  let primary = ScriptedProvider(id: "primary", turns: [[]], failAfter: [0: (0, .unreachable)])
  let backup = ScriptedProvider(id: "backup", turns: [[]], failAfter: [0: (0, .overloaded)])
  let router = try router(primary, backup)

  await #expect(throws: ProviderError.overloaded) {
    _ = try await events(of: router.stream(request, use: "conversation"))
  }
}

@Test(.timeLimit(.minutes(1))) func unknownProviderIsAConfigError() throws {
  let backup = ScriptedProvider(id: "backup", turns: [answer])

  #expect(throws: RoutingConfigError.unknownProvider("primary")) {
    _ = try Router(config: config, providers: ["backup": backup])
  }
  #expect(throws: RoutingConfigError.unknownProvider("anthropc")) {
    try loaded(
      #"{"routes":{"a":{"provider":"anthropc","model":"m","effort":"e"}},"use":{"conversation":"a"}}"#)
  }
  // Without a file the defaults apply, and they are held to the same rule.
  try withTemporaryDirectory { directory in
    #expect(throws: RoutingConfigError.unknownProvider("anthropic")) {
      try RoutingConfig.load(at: "\(directory)/absent", providers: ["p"])
    }
  }
  #expect(backup.requests.isEmpty)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    RoutingConfig(routes: config.routes, use: ["conversation": "first", "summary": "gone"]),
    RoutingConfig(
      routes: ["first": Route(name: "first", provider: "p", model: "m", effort: "e", fallback: "gone")],
      use: ["conversation": "first"]),
  ])
func unknownUseOrFallbackIsAConfigError(config: RoutingConfig) throws {
  let provider = ScriptedProvider(turns: [])
  let providers = ["primary": provider, "backup": provider, "p": provider]

  #expect(throws: RoutingConfigError.unknownRoute("gone")) {
    _ = try Router(config: config, providers: providers)
  }
  let encoded = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
  #expect(throws: RoutingConfigError.self) { try loaded(encoded) }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"conversation":"a"},"uses":{}}"#,
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e","fallbak":"a"}},"use":{"conversation":"a"}}"#,
  ])
func routingFileRefusesUnknownMembers(text: String) {
  #expect(throws: RoutingConfigError.malformed("unknown member")) { try loaded(text) }
}

@Test(.timeLimit(.minutes(1))) func routingFileRefusesSymbolicLinksAndPipes() throws {
  try withTemporaryDirectory { directory in
    let link = "\(directory)/link"
    let pipe = "\(directory)/pipe"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "\(directory)/absent")
    try #require(mkfifo(pipe, 0o600) == 0)

    for path in [link, pipe] {
      #expect(throws: RoutingConfigError.malformed("not a regular file")) {
        try RoutingConfig.load(at: path, providers: providerNames)
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [0o620, 0o602, 0o666])
func routingFileWritableByOthersIsRefused(mode: Int) throws {
  #expect(throws: RoutingConfigError.malformed("writable by others")) { try loaded(minimal, mode: mode) }
}

@Test(.timeLimit(.minutes(1)), arguments: [0o600, 0o644, 0o400])
func routingFileOnlyItsOwnerCanWriteIsRead(mode: Int) throws {
  #expect(try loaded(minimal, mode: mode).use == ["conversation": "a"])
}

@Test(.timeLimit(.minutes(1)), .enabled(if: getuid() != 0)) func routingFileRefusesAnotherOwner() {
  // A file every system has and root owns.
  #expect(throws: RoutingConfigError.malformed("not owned by this user")) {
    try RoutingConfig.load(at: "/etc/hosts", providers: providerNames)
  }
}

@Test(.timeLimit(.minutes(1))) func unknownUseIsRefused() throws {
  let text =
    #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"conversation":"a","sumary":"a"}}"#
  let refusal = RoutingConfigError.malformed(#"a use other than "conversation" or "summary""#)
  let provider = ScriptedProvider(turns: [])
  let misspelled = RoutingConfig(routes: config.routes, use: ["conversation": "first", "sumary": "first"])

  #expect(throws: refusal) { try loaded(text) }
  #expect(throws: refusal) {
    _ = try Router(config: misspelled, providers: ["primary": provider, "backup": provider])
  }
}

private let minimal =
  #"{"routes":{"a":{"provider":"p","model":"m","effort":"e"}},"use":{"conversation":"a"}}"#

@Test(.timeLimit(.minutes(1))) func answeringRouteIsReported() async throws {
  let primary = ScriptedProvider(
    id: "primary", turns: [answer, []], failAfter: [1: (0, .overloaded)])
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  let router = try router(primary, backup)

  #expect(try await attempts(of: router) == ["first"])
  #expect(try await attempts(of: router) == ["first", "second"])
}

@Test(.timeLimit(.minutes(1))) func switchConversationRoute() async throws {
  let backup = ScriptedProvider(id: "backup", turns: [answer])
  var router = try Router(config: config, providers: ["primary": backup, "backup": backup])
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

private let providerNames: Set = ["anthropic", "p"]

private let config = RoutingConfig(
  routes: [
    "first": Route(name: "first", provider: "primary", model: "m1", effort: "low", fallback: "second"),
    "second": Route(name: "second", provider: "backup", model: "m2", effort: "low"),
  ],
  use: ["conversation": "first"])

private let answer: [ModelEvent] = [.textDelta("hi"), .stop(.endTurn)]

private let request = ModelRequest(
  system: "", messages: [], tools: [], route: Route(name: "", provider: "", model: "", effort: ""))

/// The names of the routes tried for one conversation request, in order.
private func attempts(of router: Router) async throws -> [String] {
  let names = Mutex<[String]>([])
  let stream = router.stream(request, use: "conversation") { route in
    names.withLock { $0.append(route.name) }
  }
  _ = try await events(of: stream)
  return names.withLock { $0 }
}

private func router(
  _ primary: ScriptedProvider, _ backup: ScriptedProvider
) throws(RoutingConfigError) -> Router {
  try Router(config: config, providers: ["primary": primary, "backup": backup])
}

private func events(of stream: AsyncThrowingStream<ModelEvent, any Error>) async throws -> [ModelEvent] {
  var events: [ModelEvent] = []
  for try await event in stream { events.append(event) }
  return events
}

private func loaded(_ text: String, mode: Int = 0o600) throws -> RoutingConfig {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/tui-models.json"
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    return try RoutingConfig.load(at: path, providers: providerNames)
  }
}

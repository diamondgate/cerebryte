import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteGateway

@Test(.timeLimit(.minutes(1))) func aRoutesFileListsItsRoutesInOrder() throws {
  let routes = try GatewayScene.routes
  #expect(routes.routes.map(\.name) == ["claude-opus", "local-small", "claude-haiku"])
  #expect(routes.routes.allSatisfy { $0.dialect == .anthropicMessages })
  #expect(routes.routes.map(\.model) == ["model-large", "model-small", "model-fast"])
}

/// Every member of a route is read as written; `fallbacks` is false unless the route sets it.
@Test(.timeLimit(.minutes(1))) func aRouteIsReadWithEveryMember() throws {
  let plain = try ModelRoutes(parsing: file(GatewayScene.route("a", model: "m", betas: #"["b-1","b-2"]"#)))
  #expect(
    plain.routes == [
      ModelRoute(
        name: "a", dialect: .anthropicMessages, model: "m", maxTokens: 32_000,
        prices: ModelPrices(input: 3_000_000, output: 15_000_000, cacheWrite: 3_750_000, cacheRead: 300_000),
        versions: ["2023-06-01"], betas: ["b-1", "b-2"])
    ])
  let priced = #"{"input":1,"output":2,"cache_write":3,"cache_read":4}"#
  let falling = try ModelRoutes(
    parsing: file(
      GatewayScene.route(
        "a", model: "m", betas: #"["server-side-fallback-2026-07-01"]"#,
        more: #","fallbacks":true,"fallback_prices":{"m-2":\#(priced)}"#)))
  let route = try #require(falling.routes.first)
  #expect(route.fallbacks)
  #expect(route.fallbackPrices == ["m-2": ModelPrices(input: 1, output: 2, cacheWrite: 3, cacheRead: 4)])
  let stated = try ModelRoutes(
    parsing: file(GatewayScene.route("a", model: "m", more: #","fallbacks":false"#)))
  #expect(stated.routes.map(\.fallbacks) == [false])
  #expect(stated.routes.map(\.fallbackPrices) == [[:]])
  #expect(plain.routes.map(\.efforts) == [[]])
  let effortful = try ModelRoutes(
    parsing: file(GatewayScene.route("a", model: "m", more: #","efforts":["max","low","xhigh"]"#)))
  #expect(effortful.routes.map(\.efforts) == [["max", "low", "xhigh"]])
  let none = try ModelRoutes(parsing: file(GatewayScene.route("a", model: "m", more: #","efforts":[]"#)))
  #expect(none.routes.map(\.efforts) == [[]])
}

/// The bounds of a route's numbers: `max_tokens` from 1 to 128000, each price from 0 to 10^9.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (1, 0, nil), (128_000, 1_000_000_000, nil), (0, 0, ModelRoutesError.maxTokensOutOfRange),
    (128_001, 0, .maxTokensOutOfRange), (-1, 0, .maxTokensOutOfRange), (1, -1, .priceOutOfRange),
    (1, 1_000_000_001, .priceOutOfRange),
  ] as [(Int, Int, ModelRoutesError?)])
func aRoutesNumbersAreBounded(maxTokens: Int, price: Int, refusal: ModelRoutesError?) {
  for member in ["input", "output", "cache_write", "cache_read"] {
    let prices = ["input", "output", "cache_write", "cache_read"].map {
      #""\#($0)":\#($0 == member ? price : 7)"#
    }
    let route = GatewayScene.route("a", model: "m", maxTokens: maxTokens)
      .replacing(/"prices":\{[^}]*\}/, with: #""prices":{\#(prices.joined(separator: ","))}"#)
    if let refusal {
      #expect(throws: refusal, "\(member)") { try ModelRoutes(parsing: file(route)) }
    } else {
      #expect(throws: Never.self, "\(member)") { try ModelRoutes(parsing: file(route)) }
    }
  }
}

/// A routes file is refused for anything but the format it defines.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"routes":[]}"#, ModelRoutesError.empty),
    (routes(GatewayScene.route("a", model: "m"), GatewayScene.route("a", model: "m")), .duplicateName),
    (one(name: "claude-*"), .invalidName), (one(name: "two words"), .invalidName),
    (one(name: ""), .invalidName),
    (one(edit: ("anthropic-messages", "openai-chat")), .unknownDialect),
    (one(model: "two words"), .invalidModel), (one(model: ""), .invalidModel),
    (one(versions: "[]"), .noVersions), (one(versions: #"["2023 06 01"]"#), .invalidVersion),
    (one(betas: #"["a,b"]"#), .invalidBeta), (one(betas: #"[""]"#), .invalidBeta),
    (one(#","fallbacks":true"#), .fallbackPricesMissing),
    (one(#","fallbacks":true,"fallback_prices":{}"#), .fallbackPricesMissing),
    (one(#","fallback_prices":{"m-2":\#(priced)}"#), .fallbackPricesWithoutFallbacks),
    (one(#","fallbacks":false,"fallback_prices":{}"#), .fallbackPricesWithoutFallbacks),
    (one(#","fallbacks":true,"fallback_prices":{"m":\#(priced)}"#), .invalidFallbackModel),
    (one(#","fallbacks":true,"fallback_prices":{"m 2":\#(priced)}"#), .invalidFallbackModel),
    (
      one(#","fallbacks":true,"fallback_prices":{"m-2":\#(priced)}"#, edit: (#""input":1"#, #""input":-1"#)),
      .priceOutOfRange
    ),
    (one(betas: #"["server-side-fallback-2026-07-01"]"#), .fallbackBetaWithoutFallbacks),
    (one(betas: #"["Server-Side-Fallback-2026-07-01"]"#), .fallbackBetaWithoutFallbacks),
    (one(#","efforts":["low","low"]"#), .invalidEffort), (one(#","efforts":["low",""]"#), .invalidEffort),
    (one(#","efforts":["very high"]"#), .invalidEffort), (one(#","efforts":["caf\u00e9"]"#), .invalidEffort),
    (one(#","efforts":"low""#), .body(.malformedBody)), (one(#","efforts":[1]"#), .body(.malformedBody)),
    (one(#","efforts":null"#), .body(.unknownField)),
    (one(#","price":1"#), .body(.unknownField)),
    (one(#","url":"https://example.com/v1/messages""#), .body(.unknownField)),
    (one(#","fallbacks":null"#), .body(.unknownField)),
    (one(edit: (#""cache_read":300000"#, #""cache_read":300000,"batch":1"#)), .body(.unknownField)),
    (one().replacing("]}", with: #"],"upstream":"x"}"#), .body(.unknownField)),
    (one(edit: (#""name":"a""#, #""name":"a","name":"b""#)), .body(.duplicateMemberName)),
    (#"{"routes":[{"name":"a","dialect":"anthropic-messages"}]}"#, .body(.malformedBody)),
    (one(edit: (#","cache_read":300000"#, "")), .body(.malformedBody)),
    (one(edit: (#","betas":[]"#, "")), .body(.malformedBody)),
    (one(edit: (#""max_tokens":32000"#, #""max_tokens":32000.0"#)), .body(.nonIntegerNumber)),
    (one(edit: (#""input":3000000"#, #""input":9223372036854775808"#)), .body(.malformedBody)),
    (#"[]"#, .body(.malformedBody)),
  ] as [(String, ModelRoutesError)])
func aRoutesFileOutsideItsFormatIsRefused(file: String, refusal: ModelRoutesError) {
  #expect(throws: refusal) { try ModelRoutes(parsing: Data(file.utf8)) }
}

/// Each refusal's reason, as `gateway_start_refused` logs it.
@Test(.timeLimit(.minutes(1))) func eachRefusalHasItsReason() {
  let reasons: [(ModelRoutesError, String)] = [
    (.invalidModel, "invalid_model"), (.maxTokensOutOfRange, "max_tokens_out_of_range"),
    (.priceOutOfRange, "price_out_of_range"), (.noVersions, "no_versions"),
    (.invalidVersion, "invalid_version"),
    (.invalidBeta, "invalid_beta"), (.fallbackPricesMissing, "fallback_prices_missing"),
    (.fallbackPricesWithoutFallbacks, "fallback_prices_without_fallbacks"),
    (.invalidFallbackModel, "invalid_fallback_model"),
    (.fallbackBetaWithoutFallbacks, "fallback_beta_without_fallbacks"), (.invalidEffort, "invalid_effort"),
  ]
  for (error, reason) in reasons { #expect(error.reason == reason) }
}

private let priced = #"{"input":1,"output":2,"cache_write":3,"cache_read":4}"#

/// A routes file of these routes.
private func routes(_ routes: String...) -> String { #"{"routes":[\#(routes.joined(separator: ","))]}"# }

/// A routes file of one route, by default `a` sending to `m`, with `more` members after its own and `edit` made.
private func one(
  _ more: String = "", name: String = "a", model: String = "m", versions: String = #"["2023-06-01"]"#,
  betas: String = "[]", edit: (String, String)? = nil
) -> String {
  let route = GatewayScene.route(name, model: model, versions: versions, betas: betas, more: more)
  return routes(edit.map { route.replacing($0.0, with: $0.1) } ?? route)
}

private func file(_ routes: String...) -> Data {
  Data(#"{"routes":[\#(routes.joined(separator: ","))]}"#.utf8)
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
    let routes = (0..<count).map { GatewayScene.route("route-\($0)", model: "m") }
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
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    guard let quoted = try? encoder.encode(name) else { return false }
    let route = GatewayScene.route("NAME", model: "m")
      .replacing(#""NAME""#, with: String(decoding: quoted, as: UTF8.self))
    return (try? ModelRoutes(parsing: Data(#"{"routes":[\#(route)]}"#.utf8))) != nil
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

/// The document bounds each of a route's lists, and each string in them, as the routes file does: no more entries
/// than a route may list, and the pattern and longest length of each string taking what the file takes, and no more.
@Test(.timeLimit(.minutes(1))) func theAPIDocumentBoundsARoutesListsAsTheRoutesFileDoes() throws {
  let text = try String(
    contentsOf: repositoryFile("Sources/CerebryteGatewayAPI/openapi.yaml"), encoding: .utf8)
  let cap = "\(ModelRoute.maximumListCount)"
  for list in ["versions", "betas", "efforts"] {
    #expect(property(list, in: text)["maxItems"] == cap, "\(list)")
  }
  #expect(property("fallback_prices", in: text)["maxProperties"] == cap)
  func matches(_ schema: [String: String], _ value: String) throws -> Bool {
    let pattern = try NSRegularExpression(pattern: try #require(schema["pattern"]))
    let length = try #require(schema["maxLength"].flatMap { Int($0) })
    let range = NSRange(value.startIndex..., in: value)
    return value.count <= length && pattern.firstMatch(in: value, range: range)?.range == range
  }
  func quoted(_ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
  }
  func accepted(versions: String = #"["v"]"#, betas: String = "[]", model: String = "m", more: String = "")
    -> Bool
  {
    let route = GatewayScene.route("a", model: "MODEL", versions: versions, betas: betas, more: more)
      .replacing(#""MODEL""#, with: quoted(model))
    return (try? ModelRoutes(parsing: Data(#"{"routes":[\#(route)]}"#.utf8))) != nil
  }
  let priced = #"{"input":1,"output":2,"cache_write":3,"cache_read":4}"#
  let cases: [(String, String?, (String) -> Bool)] = [
    ("model", nil, { accepted(model: $0) }),
    ("versions", "items", { accepted(versions: "[\(quoted($0))]") }),
    ("betas", "items", { accepted(betas: "[\(quoted($0))]") }),
    ("efforts", "items", { accepted(more: #","efforts":[\#(quoted($0))]"#) }),
    (
      "fallback_prices", "propertyNames",
      { $0 == "m" || accepted(more: #","fallbacks":true,"fallback_prices":{\#(quoted($0)):\#(priced)}"#) }
    ),
  ]
  let values =
    (UInt8(0x20)...UInt8(0x7F)).map { String(UnicodeScalar($0)) }
    + [
      "é", "", "a,b", "context-1m-2025-08-07", String(repeating: "a", count: 255),
      String(repeating: "a", count: 256),
    ]
  for (name, nested, accepts) in cases {
    let schema = property(name, in: text, nested)
    #expect(schema["pattern"] != nil, "\(name)")
    for value in values {
      #expect(try matches(schema, value) == accepts(value), "\(name): \(value.unicodeScalars.map(\.value))")
    }
  }
}

/// The `key: value` lines directly under the schema property `name` of the gateway's document.
private func property(_ name: String, in text: String, _ nested: String? = nil) -> [String: String] {
  let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
  guard var start = lines.firstIndex(where: { $0 == "        \(name):" }) else { return [:] }
  var indent = 10
  if let nested {
    let within = lines[(start + 1)...].prefix { $0.hasPrefix("          ") || $0.isEmpty }
    guard let child = within.firstIndex(where: { $0 == "          \(nested):" }) else { return [:] }
    (start, indent) = (child, 12)
  }
  let prefix = String(repeating: " ", count: indent)
  var values: [String: String] = [:]
  for line in lines[(start + 1)...] {
    guard line.hasPrefix(prefix), !line.hasPrefix(prefix + " ") else {
      if line.hasPrefix(prefix + " ") { continue }
      break
    }
    let pair = line.dropFirst(indent).split(separator: ":", maxSplits: 1)
    guard pair.count == 2 else { continue }
    var value = pair[1].trimmingCharacters(in: .whitespaces)
    for quote in ["\"", "'"] where value.hasPrefix(quote) && value.hasSuffix(quote) && value.count >= 2 {
      value = String(value.dropFirst().dropLast())
    }
    values[String(pair[0])] = value
  }
  return values
}

/// The listing gives each route as the file does, so a client can build a request the route takes: its model, its
/// output cap, prices, versions, betas and efforts, the efforts always, empty for none, whether it allows fallbacks,
/// and their prices only when it does.
@Test(.timeLimit(.minutes(1))) func theListingGivesWhatARequestNeeds() throws {
  let prices = ModelPrices(input: 1, output: 2, cacheWrite: 3, cacheRead: 4)
  let plain = ModelRoute(
    name: "a", dialect: .anthropicMessages, model: "m", maxTokens: 32_000, prices: prices,
    versions: ["2026-10-21"], betas: [])
  let falling = ModelRoute(
    name: "b", dialect: .anthropicMessages, model: "m", maxTokens: 64_000, prices: prices,
    versions: ["2026-10-21"], betas: ["server-side-fallback-2026-07-01"], fallbacks: true,
    fallbackPrices: ["m-2": prices], efforts: ["low", "high"])
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  let listed = try [plain, falling].map {
    String(decoding: try encoder.encode(GatewayAPI.listing($0)), as: UTF8.self)
  }
  let priced = #"{"cache_read":4,"cache_write":3,"input":1,"output":2}"#
  #expect(
    listed == [
      #"{"betas":[],"dialect":"anthropic-messages","efforts":[],"fallbacks":false,"max_tokens":32000,"model":"m","#
        + #""name":"a","prices":\#(priced),"versions":["2026-10-21"]}"#,
      #"{"betas":["server-side-fallback-2026-07-01"],"dialect":"anthropic-messages","efforts":["low","high"],"#
        + #""fallback_prices":{"m-2":\#(priced)},"fallbacks":true,"max_tokens":64000,"model":"m","name":"b","#
        + #""prices":\#(priced),"versions":["2026-10-21"]}"#,
    ])
}

/// A route lists at most 32 versions, betas, efforts and fallback models, as the listing's schema promises.
@Test(.timeLimit(.minutes(1))) func aRouteListsAtMost32OfEach() throws {
  let cap = ModelRoute.maximumListCount
  #expect(cap == 32)
  func tokens(_ count: Int, _ prefix: String) -> String {
    "[" + (0..<count).map { #""\#(prefix)\#($0)""# }.joined(separator: ",") + "]"
  }
  func fallbacks(_ count: Int) -> String {
    let priced = #"{"input":1,"output":2,"cache_write":3,"cache_read":4}"#
    let models = (0..<count).map { #""m-\#($0)":\#(priced)"# }.joined(separator: ",")
    return #","fallbacks":true,"fallback_prices":{\#(models)}"#
  }
  func parse(versions: Int = 1, betas: Int = 0, more: String = "") throws(ModelRoutesError) -> ModelRoutes {
    try ModelRoutes(
      parsing: Data(
        #"{"routes":[\#(GatewayScene.route("a", model: "m", versions: tokens(versions, "v"), betas: tokens(betas, "b"), more: more))]}"#
          .utf8))
  }
  _ = try parse(versions: cap, betas: cap, more: #","efforts":\#(tokens(cap, "e"))"# + fallbacks(cap))
  #expect(throws: ModelRoutesError.invalidVersion) { try parse(versions: cap + 1) }
  #expect(throws: ModelRoutesError.invalidBeta) { try parse(betas: cap + 1) }
  #expect(throws: ModelRoutesError.invalidEffort) { try parse(more: #","efforts":\#(tokens(cap + 1, "e"))"#) }
  #expect(throws: ModelRoutesError.invalidFallbackModel) { try parse(more: fallbacks(cap + 1)) }
}

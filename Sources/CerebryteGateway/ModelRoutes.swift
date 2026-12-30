import CerebryteProtocol
import Foundation

/// The format of the provider requests a route takes.
public enum ModelDialect: String, Sendable, CaseIterable {
  case anthropicMessages = "anthropic-messages"
}

/// What a model's tokens cost, each in millionths of a USD per million tokens, from 0 to ``maximum``.
public struct ModelPrices: Equatable, Sendable, Codable {
  public let input: Int64
  public let output: Int64
  public let cacheWrite: Int64
  public let cacheRead: Int64

  /// The dearest a price may be: 1,000 USD per million tokens. A 4 MiB request read as two million tokens, at this
  /// price, costs well under 2^53 millionths of a USD, so a reservation never leaves the range `max_cost` takes.
  public static let maximum: Int64 = 1_000_000_000

  public init(input: Int64, output: Int64, cacheWrite: Int64, cacheRead: Int64) {
    self.input = input
    self.output = output
    self.cacheWrite = cacheWrite
    self.cacheRead = cacheRead
  }

  var isInRange: Bool {
    [input, output, cacheWrite, cacheRead].allSatisfy { (0...Self.maximum).contains($0) }
  }

  private enum CodingKeys: String, CodingKey {
    case input, output
    case cacheWrite = "cache_write"
    case cacheRead = "cache_read"
  }
}

/// A route the gateway serves (docs/spec/gateway.md, "Routes"): the name a `model_routes` grant names, its dialect,
/// the provider's model it sends to, the most output tokens a request may ask for, its prices, the provider API
/// versions and betas a request may name, the efforts it may ask for, and whether the provider may answer with another
/// model.
public struct ModelRoute: Equatable, Sendable {
  public let name: String
  public let dialect: ModelDialect
  /// The provider's model id: a request's `model` must be exactly this.
  public let model: String
  /// The most a request's `max_tokens` may be, from 1 to ``maximumTokensCap``.
  public let maxTokens: Int64
  public let prices: ModelPrices
  /// The `anthropic-version` values a request may name; never empty.
  public let versions: [String]
  /// The `anthropic-beta` values a request may name; may be empty.
  public let betas: [String]
  /// Whether a request may ask the provider to answer with another model when the route's model declines.
  public let fallbacks: Bool
  /// The prices of each other model that may answer, by its model id: empty unless ``fallbacks``.
  public let fallbackPrices: [String: ModelPrices]
  /// The `output_config.effort` values a request may name; empty for none, so a request on the route names none.
  public let efforts: [String]

  /// The most versions, betas, efforts or fallback models a route may list.
  public static let maximumListCount = 32

  /// The most output tokens any route may allow a request.
  public static let maximumTokensCap: Int64 = 128_000

  public init(
    name: String, dialect: ModelDialect, model: String, maxTokens: Int64, prices: ModelPrices,
    versions: [String], betas: [String], fallbacks: Bool = false, fallbackPrices: [String: ModelPrices] = [:],
    efforts: [String] = []
  ) {
    self.name = name
    self.dialect = dialect
    self.model = model
    self.maxTokens = maxTokens
    self.prices = prices
    self.versions = versions
    self.betas = betas
    self.fallbacks = fallbacks
    self.fallbackPrices = fallbackPrices
    self.efforts = efforts
  }
}

/// The routes the gateway serves, in the order its routes file lists them: strict I-JSON `{"routes": [...]}`, from one
/// to ``maximumCount`` routes, each by the rules of docs/spec/gateway.md, "Routes", and no member the file format does
/// not define, so a later field is added on purpose, never ignored.
public struct ModelRoutes: Equatable, Sendable {
  public let routes: [ModelRoute]

  /// The most routes a gateway serves, which bounds each listing and the decisions it counts.
  public static let maximumCount = 64

  /// The betas that let the provider answer with another model, by their common prefix in any case: only a route
  /// with `fallbacks` may list one, so a route without it never sends one.
  static let fallbackBetaPrefix = "server-side-fallback-"

  public init(parsing data: Data) throws(ModelRoutesError) {
    let file: RoutesFile
    do {
      file = try StrictJSONBody.decode(RoutesFile.self, from: data)
    } catch {
      throw .body(error)
    }
    guard !file.routes.isEmpty else { throw .empty }
    guard file.routes.count <= Self.maximumCount else { throw .tooMany }
    var names: Set<String> = []
    var routes: [ModelRoute] = []
    for route in file.routes {
      guard Token.isValid(route.name), !route.name.contains("*") else { throw .invalidName }
      guard names.insert(route.name).inserted else { throw .duplicateName }
      routes.append(try Self.route(route))
    }
    self.routes = routes
  }

  /// The route `route` describes, refused for the first rule it breaks.
  private static func route(_ route: RoutesFile.Route) throws(ModelRoutesError) -> ModelRoute {
    guard let dialect = ModelDialect(rawValue: route.dialect) else { throw .unknownDialect }
    guard Token.isValid(route.model) else { throw .invalidModel }
    guard (1...ModelRoute.maximumTokensCap).contains(route.maxTokens) else { throw .maxTokensOutOfRange }
    guard route.prices.isInRange else { throw .priceOutOfRange }
    guard !route.versions.isEmpty else { throw .noVersions }
    guard route.versions.count <= ModelRoute.maximumListCount, route.versions.allSatisfy(Token.isValid) else {
      throw .invalidVersion
    }
    // A comma would split the one header the betas travel in.
    guard route.betas.count <= ModelRoute.maximumListCount,
      route.betas.allSatisfy({ Token.isValid($0) && !$0.contains(",") })
    else { throw .invalidBeta }
    let efforts = route.efforts ?? []
    // Tokens are ASCII, so a set of them compares them byte for byte.
    guard efforts.count <= ModelRoute.maximumListCount, efforts.allSatisfy(Token.isValid),
      Set(efforts).count == efforts.count
    else { throw .invalidEffort }
    let fallbacks = route.fallbacks ?? false
    let fallbackPrices = route.fallbackPrices ?? [:]
    if fallbacks {
      guard !fallbackPrices.isEmpty else { throw .fallbackPricesMissing }
      guard fallbackPrices.count <= ModelRoute.maximumListCount else { throw .invalidFallbackModel }
      for (model, prices) in fallbackPrices {
        guard Token.isValid(model), model != route.model else { throw .invalidFallbackModel }
        guard prices.isInRange else { throw .priceOutOfRange }
      }
    } else {
      guard route.fallbackPrices == nil else { throw .fallbackPricesWithoutFallbacks }
      guard !route.betas.contains(where: { $0.lowercased().hasPrefix(fallbackBetaPrefix) }) else {
        throw .fallbackBetaWithoutFallbacks
      }
    }
    return ModelRoute(
      name: route.name, dialect: dialect, model: route.model, maxTokens: route.maxTokens,
      prices: route.prices, versions: route.versions, betas: route.betas, fallbacks: fallbacks,
      fallbackPrices: fallbackPrices, efforts: efforts)
  }

  /// The routes file at `path`.
  public static func load(from path: String) throws(ModelRoutesError) -> ModelRoutes {
    let data: Data
    do {
      data = try Data(contentsOf: URL(fileURLWithPath: path))
    } catch {
      throw .unreadable
    }
    return try ModelRoutes(parsing: data)
  }

  private struct RoutesFile: Codable {
    struct Route: Codable {
      let name: String
      let dialect: String
      let model: String
      let maxTokens: Int64
      let prices: ModelPrices
      let versions: [String]
      let betas: [String]
      let fallbacks: Bool?
      let fallbackPrices: [String: ModelPrices]?
      let efforts: [String]?

      private enum CodingKeys: String, CodingKey {
        case name, dialect, model, prices, versions, betas, fallbacks, efforts
        case maxTokens = "max_tokens"
        case fallbackPrices = "fallback_prices"
      }
    }

    let routes: [Route]
  }
}

/// Why a routes file was refused: the gateway does not start. ``reason`` is logged as the refusal's `detail`.
public enum ModelRoutesError: Error, Equatable, Sendable {
  case unreadable
  /// Not strict I-JSON of the file's format.
  case body(StrictJSONBodyError)
  /// It lists no route.
  case empty
  /// It lists more than ``ModelRoutes/maximumCount`` routes.
  case tooMany
  /// A name that is not a token, or holds `*`, which only a grant's pattern may.
  case invalidName
  case duplicateName
  case unknownDialect
  /// A model id that is not a token.
  case invalidModel
  /// A `max_tokens` outside 1 to ``ModelRoute/maximumTokensCap``.
  case maxTokensOutOfRange
  /// A price outside 0 to ``ModelPrices/maximum``.
  case priceOutOfRange
  /// A route that lists no `anthropic-version`.
  case noVersions
  /// A version that is not a token.
  case invalidVersion
  /// A beta that is not a token, or holds a comma.
  case invalidBeta
  /// `fallbacks` with no other model priced.
  case fallbackPricesMissing
  /// `fallback_prices` on a route without `fallbacks`.
  case fallbackPricesWithoutFallbacks
  /// A model priced in `fallback_prices` whose id is not a token, or is the route's own model.
  case invalidFallbackModel
  /// A fallback beta on a route without `fallbacks`.
  case fallbackBetaWithoutFallbacks
  /// An effort that is not a token, or is listed twice.
  case invalidEffort

  public var reason: String {
    switch self {
    case .unreadable: "unreadable"
    case .body(let error): error.rawValue
    case .empty: "empty"
    case .tooMany: "too_many_routes"
    case .invalidName: "invalid_name"
    case .duplicateName: "duplicate_name"
    case .unknownDialect: "unknown_dialect"
    case .invalidModel: "invalid_model"
    case .maxTokensOutOfRange: "max_tokens_out_of_range"
    case .priceOutOfRange: "price_out_of_range"
    case .noVersions: "no_versions"
    case .invalidVersion: "invalid_version"
    case .invalidBeta: "invalid_beta"
    case .fallbackPricesMissing: "fallback_prices_missing"
    case .fallbackPricesWithoutFallbacks: "fallback_prices_without_fallbacks"
    case .invalidFallbackModel: "invalid_fallback_model"
    case .fallbackBetaWithoutFallbacks: "fallback_beta_without_fallbacks"
    case .invalidEffort: "invalid_effort"
    }
  }
}

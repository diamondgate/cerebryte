import CerebryteAgent
import CerebryteGatewayAPI
import CerebryteProtocol
import Foundation

/// A route the gateway lists (docs/spec/gateway.md, "Routes"), as far as the transport reads it: one of the
/// `anthropic-messages` dialect, within the bounds the routes file holds every route to.
struct GatewayRoute: Equatable, Sendable {
  static let dialect = "anthropic-messages"
  /// The betas that ask the provider to answer with another model, which only a route with `fallbacks` takes.
  static let fallbackBetaPrefix = "server-side-fallback-"
  private static let maxTokensBound: ClosedRange<Int64> = 1...128_000
  private static let priceBound: ClosedRange<Int64> = 0...1_000_000_000

  let name: String
  let model: String
  let maxTokens: Int64
  let versions: [String]
  let betas: [String]
  let efforts: [String]
  let fallbacks: Bool
  /// The route's prices, then each fallback model's: what the reservation is reckoned from.
  let prices: [Components.Schemas.ModelPrices]

  /// Nil for a route of another dialect, which the transport skips, and for one outside the routes file's bounds,
  /// whose reservation it could not reckon.
  init?(_ listed: Components.Schemas.ModelRoute) {
    let fallbackPrices = listed.fallback_prices?.additionalProperties.values.map { $0 } ?? []
    let prices = [listed.prices] + (listed.fallbacks ? fallbackPrices : [])
    guard listed.dialect == Self.dialect, Self.maxTokensBound.contains(listed.max_tokens),
      prices.allSatisfy({ price in
        [price.input, price.output, price.cache_write, price.cache_read].allSatisfy(Self.priceBound.contains)
      })
    else { return nil }
    name = listed.name
    model = listed.model
    maxTokens = listed.max_tokens
    versions = listed.versions
    betas = listed.betas
    efforts = listed.efforts
    fallbacks = listed.fallbacks
    self.prices = prices
  }

  /// The gateway's reservation for a provider request of `count` bytes, in millionths of a USD
  /// (docs/spec/gateway.md, "Starting"): its bytes, halved and rounded up, as tokens at the dearest input price, and
  /// the route's `max_tokens` at the dearest output price, of the route's prices and every fallback model's, rounded
  /// up. An input price is the dearest of `input`, `cache_write` and `cache_read`. `count` is at most a start body's
  /// size, and each price within its bound, so nothing overflows.
  func reservation(forBodyOf count: Int) -> Int64 {
    let input = prices.map { max($0.input, $0.cache_write, $0.cache_read) }.max() ?? 0
    let output = prices.map(\.output).max() ?? 0
    let tokens = Int64(count / 2 + count % 2)
    return (tokens * input + maxTokens * output + 999_999) / 1_000_000
  }

  /// The first bound of the route that `request` breaks, as the gateway's detail token for it
  /// (docs/spec/gateway.md, "The provider request"); nil when it keeps them all. The gateway checks every bound
  /// again: these are the ones its listing names, checked before anything is signed or started.
  func brokenBound(by request: ProviderRequest) -> String? {
    guard versions.contains(request.version) else { return "version_not_allowed" }
    for beta in request.betas {
      if !fallbacks, beta.hasPrefix(Self.fallbackBetaPrefix) { return "fallbacks_not_allowed" }
      guard betas.contains(beta) else { return "beta_not_allowed" }
    }
    if request.hasFallbacks, !fallbacks { return "fallbacks_not_allowed" }
    guard let maxTokens = request.maxTokens, (1...self.maxTokens).contains(maxTokens) else {
      return "max_tokens_out_of_range"
    }
    if let effort = request.effort, !efforts.contains(effort) { return "effort_not_allowed" }
    return nil
  }
}

/// What the transport reads of a provider request: the members a route bounds, and the version and betas its
/// headers name. Its body is sent as it is, never rewritten, since the start signs its bytes.
struct ProviderRequest: Sendable {
  let body: Data
  let model: String?
  let maxTokens: Int64?
  let effort: String?
  let hasFallbacks: Bool
  let version: String
  let betas: [String]

  /// Refuses a body larger than a whole start body, one that is not a JSON object, and a request that names no
  /// `anthropic-version`, which every start must. One that does not fit beside its signed object, its length and
  /// its salt is refused once signed, unsent.
  init(_ request: HTTPRequestParts) throws(FinalProviderError) {
    guard request.body.count <= ModelRequestObject.maximumStartSize else {
      throw FinalProviderError(.badRequest("body_too_large"))
    }
    guard let value = try? JSONDecoder().decode(JSONValue.self, from: request.body),
      case .object(let members) = value
    else { throw FinalProviderError(.badRequest("malformed_body")) }
    body = request.body
    if case .string(let model) = members["model"] { self.model = model } else { model = nil }
    if case .integer(let maxTokens) = members["max_tokens"] {
      self.maxTokens = maxTokens
    } else {
      maxTokens = nil
    }
    if case .string(let effort) = members["output_config"]?["effort"] {
      self.effort = effort
    } else {
      effort = nil
    }
    hasFallbacks = members["fallbacks"] != nil
    // Only these two of its headers are read; none is sent.
    let header = { (name: String) in request.headers.first { $0.key.lowercased() == name }?.value }
    guard let version = header("anthropic-version") else {
      throw FinalProviderError(.badRequest("version_not_allowed"))
    }
    self.version = version
    betas =
      header("anthropic-beta")?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty } ?? []
  }
}

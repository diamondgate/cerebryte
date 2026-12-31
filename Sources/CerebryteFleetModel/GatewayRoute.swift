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

  /// The effort levels in order, for the nearest one a route allows.
  static let effortOrder = ["low", "medium", "high", "xhigh", "max"]

  /// `request` shaped to keep the bounds the route's listing names (docs/spec/gateway.md, "The provider request"),
  /// before anything is signed: a `max_tokens` above the route's is lowered to it, an effort the route does not
  /// allow becomes the nearest it does, or is dropped on a route that lists none, which runs at the model's default,
  /// and on a route without `fallbacks` the request's `fallbacks` and fallback betas are dropped. The body is
  /// encoded again only when it changed. A bound it cannot keep is refused with the gateway's detail token for it.
  /// The gateway checks every bound again.
  func shaped(_ request: ProviderRequest) throws(FinalProviderError) -> ShapedRequest {
    guard versions.contains(request.version) else { throw Self.refused("version_not_allowed") }
    var members = request.members
    var changed = false
    var betas = request.betas
    var droppedFallbacks = false
    if !fallbacks {
      betas.removeAll { $0.hasPrefix(Self.fallbackBetaPrefix) }
      droppedFallbacks = betas.count != request.betas.count
      if members.removeValue(forKey: "fallbacks") != nil { (changed, droppedFallbacks) = (true, true) }
    }
    guard betas.allSatisfy(self.betas.contains) else { throw Self.refused("beta_not_allowed") }
    guard let asked = request.maxTokens, asked >= 1 else { throw Self.refused("max_tokens_out_of_range") }
    // Lowered without a note: a reply that reaches the output limit is told already, by the conversation's notice
    // for a `.maxTokens` stop (CerebryteAgent, Conversation.swift). That notice is not to be removed without a
    // RequestAdjustment for this added here.
    if asked > maxTokens { (members["max_tokens"], changed) = (.integer(maxTokens), true) }
    var effort: RequestAdjustment.Effort?
    if let askedEffort = request.effort, !efforts.contains(askedEffort),
      case .object(var config) = members["output_config"]
    {
      // A route that lists none takes no request that names an effort (docs/spec/gateway.md, "Routes").
      let sent = efforts.isEmpty ? nil : nearestEffort(to: askedEffort)
      guard sent != nil || efforts.isEmpty else { throw Self.refused("effort_not_allowed") }
      config["effort"] = sent.map(JSONValue.string)
      (members["output_config"], changed) = (config.isEmpty ? nil : .object(config), true)
      effort = RequestAdjustment.Effort(from: askedEffort, to: sent)
    }
    let body: Data
    do {
      body = changed ? try JSONValue.object(members).encoded() : request.body
    } catch {
      throw Self.refused("malformed_body")
    }
    guard body.count <= ModelRequestObject.maximumStartSize else { throw Self.refused("body_too_large") }
    let adjustment =
      effort != nil || droppedFallbacks
      ? RequestAdjustment(route: name, effort: effort, droppedFallbacks: droppedFallbacks) : nil
    return ShapedRequest(body: body, version: request.version, betas: betas, adjustment: adjustment)
  }

  /// Of the efforts the route allows that are in ``effortOrder``, the one nearest `effort` in that order, the lower
  /// of two as near; nil for an effort outside the order, or a route that allows none in it.
  private func nearestEffort(to effort: String) -> String? {
    guard let asked = Self.effortOrder.firstIndex(of: effort) else { return nil }
    return Self.effortOrder.indices.filter { efforts.contains(Self.effortOrder[$0]) }
      .min { (abs($0 - asked), $0) < (abs($1 - asked), $1) }
      .map { Self.effortOrder[$0] }
  }

  private static func refused(_ token: String) -> FinalProviderError {
    FinalProviderError(.badRequest(token))
  }
}

/// A provider request shaped to its route, as it is signed: its bytes are never changed after.
struct ShapedRequest: Sendable {
  let body: Data
  let version: String
  let betas: [String]
  /// What shaping changed that the user is told of; nil when nothing was, or only `max_tokens`.
  let adjustment: RequestAdjustment?
}

/// What the transport changed of a request to fit its gateway route before signing it, so that the user can be
/// told: an effort the route does not allow, sent as the nearest it does or dropped, or the request's ask for the
/// provider's fallback to another model, dropped on a route that takes none. It names the route and effort levels
/// only, never any other part of the request.
public struct RequestAdjustment: Equatable, Sendable {
  /// The effort the request named, and the one sent instead.
  public struct Effort: Equatable, Sendable {
    public let from: String
    /// Nil when none was sent, on a route that lists no effort: the model's default runs.
    public let to: String?

    public init(from: String, to: String?) {
      self.from = from
      self.to = to
    }
  }

  public let route: String
  public let effort: Effort?
  public let droppedFallbacks: Bool

  public init(route: String, effort: Effort?, droppedFallbacks: Bool) {
    self.route = route
    self.effort = effort
    self.droppedFallbacks = droppedFallbacks
  }
}

/// What the transport reads of a provider request: its members, those a route bounds read out, and the version and
/// betas its headers name. Its body is shaped to its route before it is signed, and sent as it was signed.
struct ProviderRequest: Sendable {
  let body: Data
  let members: [String: JSONValue]
  let model: String?
  let maxTokens: Int64?
  let effort: String?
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
    self.members = members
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

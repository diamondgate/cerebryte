import Foundation

/// Which provider and model answer one kind of use.
public struct Route: Codable, Equatable, Sendable {
  public var name: String
  public var provider: String
  public var model: String
  public var effort: String
  /// The name of the route to try when this one's provider cannot answer.
  public var fallback: String?

  public init(name: String, provider: String, model: String, effort: String, fallback: String? = nil) {
    self.name = name
    self.provider = provider
    self.model = model
    self.effort = effort
    self.fallback = fallback
  }
}

/// Why a routing config or a choice of route was refused.
public enum RoutingConfigError: Error, Equatable {
  /// The file cannot be read as a routing config, for this reason.
  case malformed(String)
  /// No route has this name.
  case unknownRoute(String)
  /// Following the fallbacks from this route leads back to a route already tried.
  case fallbackCycle(String)
}

/// The routes to choose from, and which one each kind of use takes.
public struct RoutingConfig: Codable, Equatable, Sendable {
  /// Routes by name.
  public var routes: [String: Route]
  /// Route names by use, such as "conversation".
  public var use: [String: String]

  public init(routes: [String: Route], use: [String: String]) {
    self.routes = routes
    self.use = use
  }

  public static let defaults = RoutingConfig(
    routes: [
      "default": Route(
        name: "default", provider: "anthropic", model: "claude-opus-5-6", effort: "medium", fallback: "quick"),
      "quick": Route(name: "quick", provider: "anthropic", model: "claude-haiku-5-5", effort: "low"),
    ],
    use: ["conversation": "default", "summary": "quick"])

  /// A route as a file writes it, where its key is its name.
  private struct Entry: Decodable {
    var name: String?
    var provider: String
    var model: String
    var effort: String
    var fallback: String?
  }

  private enum CodingKeys: CodingKey {
    case routes, use
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    use = try container.decode([String: String].self, forKey: .use)
    let entries = try container.decode([String: Entry].self, forKey: .routes)
    routes = [:]
    for (key, entry) in entries {
      guard entry.name ?? key == key else {
        throw DecodingError.dataCorruptedError(
          forKey: .routes, in: container, debugDescription: "a route's name differs from its key")
      }
      routes[key] = Route(
        name: key, provider: entry.provider, model: entry.model, effort: entry.effort,
        fallback: entry.fallback)
    }
  }

  /// The config in the file at `path`; ``defaults`` when there is no file.
  public static func load(at path: String) throws(RoutingConfigError) -> RoutingConfig {
    let data: Data?
    do {
      guard let attributes = try ConfigFile.attributes(at: path) else { return .defaults }
      guard ConfigFile.isRegularFile(attributes) else {
        throw RoutingConfigError.malformed("not a regular file")
      }
      data = try ConfigFile.contents(at: path)
    } catch let error as RoutingConfigError {
      throw error
    } catch {
      throw .malformed("cannot be read")
    }
    guard let data else { throw .malformed(ConfigFile.tooLong) }
    guard let config = try? JSONDecoder().decode(RoutingConfig.self, from: data) else {
      throw .malformed("not a routing config")
    }
    try config.check()
    return config
  }

  /// Refuses a config the router could not follow to an end.
  fileprivate func check() throws(RoutingConfigError) {
    let names =
      routes.values.flatMap { [$0.name, $0.provider, $0.model, $0.effort] } + routes.keys + use.keys
      + use.values + routes.values.compactMap(\.fallback)
    guard names.allSatisfy(Self.isPlainName) else {
      throw .malformed("names must be 1 to 128 printable ASCII characters")
    }
    guard use["conversation"] != nil else { throw .malformed(#"no route for "conversation""#) }
    if let missing = (use.values + routes.values.compactMap(\.fallback)).filter({ routes[$0] == nil }).min() {
      throw .unknownRoute(missing)
    }
    for start in routes.keys.sorted() {
      var tried: Set<String> = []
      var next: String? = start
      while let name = next {
        guard tried.insert(name).inserted else { throw .fallbackCycle(start) }
        next = routes[name]?.fallback
      }
    }
  }

  /// Names end up in errors and on the terminal, so they hold nothing that could drive or flood it.
  private static func isPlainName(_ name: String) -> Bool {
    (1...128).contains(name.utf8.count) && name.utf8.allSatisfy { (0x20...0x7E).contains($0) }
  }
}

/// Sends each request to the route for its use, falling back while a route's provider cannot answer.
public struct Router: Sendable {
  private var config: RoutingConfig
  private let providers: [String: any ModelProvider]

  /// `config` must be one that ``RoutingConfig/load(at:)`` would accept; `providers` are keyed by the names its
  /// routes use.
  public init(config: RoutingConfig, providers: [String: any ModelProvider]) {
    do {
      try config.check()
    } catch {
      preconditionFailure("unusable routing config: \(error)")
    }
    self.config = config
    self.providers = providers
  }

  /// The route `use` takes; a use the config does not name takes the conversation's.
  public func route(for use: String) -> Route {
    guard let name = config.use[use] ?? config.use["conversation"], let route = config.routes[name] else {
      preconditionFailure("a checked routing config has a route for every use")
    }
    return route
  }

  /// Makes the route `name` the conversation's until it is switched again.
  public mutating func switchConversationRoute(to name: String) throws(RoutingConfigError) {
    guard config.routes[name] != nil else {
      throw .unknownRoute(String(String.UnicodeScalarView(name.unicodeScalars.prefix(64))))
    }
    config.use["conversation"] = name
  }

  /// The response to `request` from the route for `use`, which replaces the request's own route. While a
  /// provider fails before its first event for want of reach, capacity, quota or a credential, the route's
  /// fallback is tried; any other failure, and any failure after an event, is the stream's.
  public func stream(_ request: ModelRequest, use: String) -> AsyncThrowingStream<ModelEvent, any Error> {
    let first = route(for: use)
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          try await relay(request, from: first, into: continuation)
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func relay(
    _ request: ModelRequest, from first: Route,
    into continuation: AsyncThrowingStream<ModelEvent, any Error>.Continuation
  ) async throws {
    var request = request
    request.route = first
    while true {
      var answered = false
      do {
        // A provider this client does not have is one it cannot reach.
        guard let provider = providers[request.route.provider] else { throw ProviderError.unreachable }
        for try await event in provider.stream(request) {
          answered = true
          continuation.yield(event)
        }
        return
      } catch let error as ProviderError where !answered && error.allowsFallback {
        guard !Task.isCancelled, let next = request.route.fallback.flatMap({ config.routes[$0] }) else {
          throw error
        }
        request.route = next
      }
    }
  }
}

extension ProviderError {
  /// Whether another route might answer where this one could not.
  fileprivate var allowsFallback: Bool {
    switch self {
    case .unreachable, .overloaded, .rateLimited, .noCredential: true
    case .unauthorized, .badRequest, .streamEnded: false
    }
  }
}

import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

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
  /// A route names this provider, and the client has none by that name.
  case unknownProvider(String)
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

  /// The config in the file at `path`; ``defaults`` when there is no file. `providers` are the names of the
  /// providers the client has: a config whose routes use any other is refused. So is a file that another user
  /// owns or can write, who could otherwise choose where conversations are sent.
  public static func load(
    at path: String, providers: Set<String>
  ) throws(RoutingConfigError) -> RoutingConfig {
    let file: (info: stat, contents: Data?)?
    do {
      file = try ConfigFile.read(at: path)
    } catch {
      throw .malformed(error.rawValue)
    }
    let config = try file.map { file throws(RoutingConfigError) in
      guard file.info.st_uid == getuid() else { throw .malformed("not owned by this user") }
      guard file.info.st_mode & 0o022 == 0 else { throw .malformed("writable by others") }
      guard let data = file.contents else { throw .malformed(ConfigFile.tooLong) }
      return try parse(data)
    }
    let checked = config ?? .defaults
    try checked.check(providers: providers)
    return checked
  }

  /// Unknown members are refused: a misspelled "fallback" would otherwise be dropped without a word.
  private static func parse(_ data: Data) throws(RoutingConfigError) -> RoutingConfig {
    do {
      try DuplicateKeyScan.check(data)
    } catch {
      throw .malformed(error.rawValue)
    }
    let decoder = JSONDecoder()
    guard let document = try? decoder.decode(JSONValue.self, from: data),
      let config = try? decoder.decode(RoutingConfig.self, from: data)
    else { throw .malformed("not a routing config") }
    guard hasOnlyKnownMembers(document) else { throw .malformed("unknown member") }
    return config
  }

  private static func hasOnlyKnownMembers(_ document: JSONValue) -> Bool {
    guard case .object(let members) = document, case .object(let routes) = members["routes"] else {
      return false
    }
    let routeMembers: Set = ["name", "provider", "model", "effort", "fallback"]
    return members.keys.allSatisfy { ["routes", "use"].contains($0) }
      && routes.values.allSatisfy { route in
        guard case .object(let fields) = route else { return false }
        return fields.keys.allSatisfy(routeMembers.contains)
      }
  }

  /// Refuses a config the router could not follow to an end.
  fileprivate func check(providers: Set<String>) throws(RoutingConfigError) {
    let names =
      routes.values.flatMap { [$0.name, $0.provider, $0.model, $0.effort] } + routes.keys + use.keys
      + use.values + routes.values.compactMap(\.fallback)
    guard names.allSatisfy(Self.isPlainName) else {
      throw .malformed("names must be 1 to 128 printable ASCII characters")
    }
    guard use.keys.allSatisfy({ ["conversation", "summary"].contains($0) }) else {
      throw .malformed(#"a use other than "conversation" or "summary""#)
    }
    guard use["conversation"] != nil else { throw .malformed(#"no route for "conversation""#) }
    if let missing = (use.values + routes.values.compactMap(\.fallback)).filter({ routes[$0] == nil }).min() {
      throw .unknownRoute(missing)
    }
    if let missing = routes.values.map(\.provider).filter({ !providers.contains($0) }).min() {
      throw .unknownProvider(missing)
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

  /// `providers` are keyed by the names routes use. Refuses a config that names a route or a provider there is
  /// not, or whose fallbacks never end.
  public init(config: RoutingConfig, providers: [String: any ModelProvider]) throws(RoutingConfigError) {
    try config.check(providers: Set(providers.keys))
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

  /// Every route there is, by name.
  public var routes: [Route] { config.routes.values.sorted { $0.name < $1.name } }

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
  ///
  /// `onAttempt` is called with each route before it is tried, so before any of its events: the last route it
  /// named is the one that answered or failed, and a second call means a fallback.
  public func stream(
    _ request: ModelRequest, use: String, onAttempt: @escaping @Sendable (Route) -> Void = { _ in }
  ) -> AsyncThrowingStream<ModelEvent, any Error> {
    let first = route(for: use)
    return AsyncThrowingStream { continuation in
      let task = Task {
        do {
          try await relay(request, from: first, onAttempt: onAttempt, into: continuation)
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func relay(
    _ request: ModelRequest, from first: Route, onAttempt: @Sendable (Route) -> Void,
    into continuation: AsyncThrowingStream<ModelEvent, any Error>.Continuation
  ) async throws {
    var request = request
    request.route = first
    while true {
      guard let provider = providers[request.route.provider] else {
        preconditionFailure("a checked routing config has a provider for every route")
      }
      onAttempt(request.route)
      var answered = false
      do {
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
    // A budget of the fleet's gateway holds for each of the device's routes, not one route alone.
    case .unauthorized, .badRequest, .streamEnded, .budgetExhausted: false
    // A request that may have started is charged; another route would start and charge a second one.
    case .outcomeUnknown: false
    }
  }
}

import CerebryteProtocol
import Foundation

/// The format of the provider requests a route takes.
public enum ModelDialect: String, Sendable, CaseIterable {
  case anthropicMessages = "anthropic-messages"
}

/// A route the gateway serves (docs/spec/gateway.md, "Operations"): the name a `model_routes` grant names, and its
/// dialect.
public struct ModelRoute: Equatable, Sendable {
  public let name: String
  public let dialect: ModelDialect

  public init(name: String, dialect: ModelDialect) {
    self.name = name
    self.dialect = dialect
  }
}

/// The routes the gateway serves, in the order its routes file lists them: strict I-JSON `{"routes": [{"name",
/// "dialect"}]}`, from one to ``maximumCount`` routes, each name a token without `*` and listed once, each dialect one the gateway
/// knows, and no member the file format does not define, so a later field is added on purpose, never ignored.
public struct ModelRoutes: Equatable, Sendable {
  public let routes: [ModelRoute]

  /// The most routes a gateway serves, which bounds each listing and the decisions it counts.
  public static let maximumCount = 64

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
      guard let dialect = ModelDialect(rawValue: route.dialect) else { throw .unknownDialect }
      routes.append(ModelRoute(name: route.name, dialect: dialect))
    }
    self.routes = routes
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

  public var reason: String {
    switch self {
    case .unreadable: "unreadable"
    case .body(let error): error.rawValue
    case .empty: "empty"
    case .tooMany: "too_many_routes"
    case .invalidName: "invalid_name"
    case .duplicateName: "duplicate_name"
    case .unknownDialect: "unknown_dialect"
    }
  }
}

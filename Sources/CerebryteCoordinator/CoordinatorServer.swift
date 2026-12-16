import Hummingbird
import OpenAPIHummingbird

/// Builds the coordinator's HTTP application.
public enum CoordinatorServer {
  /// Loopback by default: the API is reached through enrolled, encrypted sessions,
  /// never by exposing the coordinator directly.
  public static let defaultHost = "127.0.0.1"
  /// 23732 spells CEREB on a phone keypad.
  public static let defaultPort = 23732

  public static func makeApplication(
    host: String = defaultHost,
    port: Int = defaultPort
  ) throws -> some ApplicationProtocol {
    let router = Router()
    try CoordinatorAPI().registerHandlers(on: router)
    return Application(
      router: router,
      configuration: .init(address: .hostname(host, port: port), serverName: "cerebryte-coordinator")
    )
  }
}

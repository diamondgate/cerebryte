import CerebryteQueue
import Hummingbird
import Logging
import OpenAPIHummingbird
import OpenAPIRuntime

/// Builds the coordinator's HTTP application.
public enum CoordinatorServer {
  /// Loopback by default: the API is reached through enrolled, encrypted sessions,
  /// never by exposing the coordinator directly.
  public static let defaultHost = "127.0.0.1"
  /// 23732 spells CEREB on a phone keypad.
  public static let defaultPort = 23732

  public struct Configuration: Sendable {
    public var host: String
    public var port: Int
    /// Closes connections idle this long. Longer than the longest claim wait, which the server does not
    /// count as idle anyway: a request is in progress.
    public var idleTimeoutSeconds: Int64

    public init(
      host: String = CoordinatorServer.defaultHost, port: Int = CoordinatorServer.defaultPort,
      idleTimeoutSeconds: Int64 = 60
    ) {
      self.host = host
      self.port = port
      self.idleTimeoutSeconds = idleTimeoutSeconds
    }
  }

  /// The coordinator's HTTP application over `queue`. `onServerRunning` is called once the server has bound its
  /// address and listens; a run that cannot bind it throws instead.
  public static func makeApplication(
    queue: JobQueue, configuration: Configuration = Configuration(),
    logger: Logger = Logger(label: "cerebryte-coordinator"),
    onServerRunning: @escaping @Sendable () async -> Void = {}
  ) throws -> some ApplicationProtocol {
    let router = Router()
    // Requests the generated code cannot decode (wrong media type, missing or malformed parameters) get
    // their 4xx status instead of a 500.
    try CoordinatorAPI(queue: queue, logger: logger).registerHandlers(
      on: router, middlewares: [ErrorHandlingMiddleware()])
    return Application(
      router: router,
      server: .http1(configuration: .init(idleTimeout: .seconds(configuration.idleTimeoutSeconds))),
      configuration: .init(
        address: .hostname(configuration.host, port: configuration.port), serverName: "cerebryte-coordinator"),
      services: [SweepService(queue: queue, sleeper: ContinuousClock(), logger: logger)],
      onServerRunning: { _ in await onServerRunning() },
      logger: logger
    )
  }
}

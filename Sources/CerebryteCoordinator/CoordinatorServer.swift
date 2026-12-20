import CerebryteQueue
import Hummingbird
import Logging
import OpenAPIHummingbird
import OpenAPIRuntime
import ServiceLifecycle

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

  /// The long-poll claim's path, from the API description.
  private static let claimPath = "/attempts/claim"

  /// The coordinator's HTTP application over `queue`, running `services` beside the server and the queue's sweep.
  /// `onServerRunning` is called once the server has bound its address and listens; a run that cannot bind it throws
  /// instead.
  public static func makeApplication(
    queue: JobQueue, configuration: Configuration = Configuration(),
    logger: Logger = Logger(label: "cerebryte-coordinator"), services: [any Service] = [],
    onServerRunning: @escaping @Sendable () async -> Void = {}
  ) throws -> some ApplicationProtocol {
    let router = Router()
    router.add(middleware: WithdrawOnDisconnectMiddleware(path: claimPath))
    // Requests the generated code cannot decode (wrong media type, missing or malformed parameters) get
    // their 4xx status instead of a 500. Each handler is also recorded, for a session's requests.
    try CoordinatorAPI(queue: queue, logger: logger).registerHandlers(
      on: RecordingTransport(transport: router, recorded: RecordedHandlers()),
      middlewares: [ErrorHandlingMiddleware()])
    let sweep: any Service = SweepService(queue: queue, sleeper: ContinuousClock(), logger: logger)
    return Application(
      router: router,
      server: .http1(configuration: .init(idleTimeout: .seconds(configuration.idleTimeoutSeconds))),
      configuration: .init(
        address: .hostname(configuration.host, port: configuration.port), serverName: "cerebryte-coordinator"),
      services: [sweep] + services,
      onServerRunning: { _ in await onServerRunning() },
      logger: logger
    )
  }
}

/// The server does not cancel a handler when its client disconnects. For the long-poll `path`, this cancels the
/// handler as soon as the connection's inbound side closes, so a claim that can no longer be answered is
/// withdrawn instead of being offered a job.
struct WithdrawOnDisconnectMiddleware<Context: RequestContext>: RouterMiddleware {
  let path: String

  func handle(
    _ request: Request, context: Context, next: (Request, Context) async throws -> Response
  ) async throws -> Response {
    guard request.uri.path == path else { return try await next(request, context) }
    do {
      return try await request.body.consumeWithCancellationOnInboundClose { body in
        var request = request
        request.body = body
        return try await next(request, context)
      }
    } catch is CancellationError {
      // The peer has gone: nothing reads this answer, and the server need not log the cancellation as a failure.
      return Response(status: .noContent)
    }
  }
}

import CerebryteCore
import CerebryteLocalAPI
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import Hummingbird
import Logging
import NIOCore
import OpenAPIHummingbird
import OpenAPIRuntime
import Synchronization

/// The scrape listener: a listener of its own, on a loopback address, that serves the node-local API's one read, the
/// metrics as text, to a caller presenting the scrape token (docs/operations.md, "Scraping the metrics"). The
/// coordinator runs it beside the control API's listener, never as a path on it; a worker beside its engine. It is
/// never relayed, and absent unless it is configured. It holds `metrics_scrape_connections_max` connections at most
/// (``ConnectionLimit``), closes one whose answers go out slower than `metrics_scrape_write_min_bytes_per_second`
/// after `metrics_scrape_write_stall_seconds`, or wait longer than `metrics_scrape_write_wait_max_seconds`
/// (``WriteStallBound``), and counts its errors accepting connections (``AcceptErrors``).
public enum ScrapeListener {
  public struct Configuration: Sendable {
    public var address: ScrapeAddress
    public var token: ScrapeToken
    public var settings: ScrapeSettings
    /// Closes connections idle this long.
    public var idleTimeoutSeconds: Int64

    public init(
      address: ScrapeAddress, token: ScrapeToken, settings: ScrapeSettings = ScrapeSettings(),
      idleTimeoutSeconds: Int64 = 60
    ) {
      self.address = address
      self.token = token
      self.settings = settings
      self.idleTimeoutSeconds = idleTimeoutSeconds
    }
  }

  /// The listener over `metrics`, run as a service beside the control API's, or beside a worker's engine.
  /// `onServerRunning` is called with the port it listens on once it is bound.
  ///
  /// - Parameters:
  ///   - metrics: where every scrape and the listener's connections are counted, and, unless `snapshot` is given,
  ///     what is served.
  ///   - snapshot: what is served, as of a Unix time: for a process that serves more than its registry, or labels
  ///     it.
  ///   - clock: wall time for the snapshot's `collected_at` and the windows of the refusal and connection logs.
  ///   - uptime: measures the cache interval.
  public static func makeApplication(
    configuration: Configuration, metrics: MetricRegistry,
    snapshot: (@Sendable (_ collectedAt: Double) -> MetricsSnapshot)? = nil,
    clock: any WallClock = SystemWallClock(),
    uptime: some Clock<Duration> = ContinuousClock(), logger: Logger,
    onServerRunning: @escaping @Sendable (Int?) async -> Void = { _ in }
  ) throws -> some ApplicationProtocol {
    try makeApplication(
      configuration: configuration, metrics: metrics, snapshot: snapshot, clock: clock, uptime: uptime,
      logger: logger, onListening: { await onServerRunning($0.localAddress?.port) })
  }

  /// The listener as the public `makeApplication` makes it, with `onListening` called with its listening socket
  /// once it listens and is watched for accept errors (``AcceptErrors``): a test reaches the socket through it.
  static func makeApplication(
    configuration: Configuration, metrics: MetricRegistry,
    snapshot: (@Sendable (_ collectedAt: Double) -> MetricsSnapshot)? = nil,
    clock: any WallClock = SystemWallClock(),
    uptime: some Clock<Duration> = ContinuousClock(), logger: Logger,
    onListening: @escaping @Sendable (any Channel) async -> Void
  ) throws -> some ApplicationProtocol {
    try configuration.settings.validate()
    let served = snapshot ?? { metrics.snapshot(collectedAt: $0) }
    let cache = ScrapeCache(seconds: configuration.settings.cacheSeconds, uptime: uptime) {
      PrometheusTextEncoder.encode(served(clock.now().timeIntervalSince1970))
    }
    let router = Router()
    try LocalMetricsAPI(cache: cache).registerHandlers(on: router, middlewares: [ErrorHandlingMiddleware()])
    let gate = ScrapeGate(
      token: configuration.token, metrics: metrics, clock: clock,
      window: configuration.settings.refusalLogWindowSeconds, logger: logger)
    let address = configuration.address
    let limit = ConnectionLimit(
      listener: .scrape, maximum: configuration.settings.connectionsMaximum, metrics: metrics, clock: clock,
      logger: logger)
    let acceptErrors = AcceptErrors(listener: .scrape, metrics: metrics, clock: clock, logger: logger)
    return Application(
      responder: ScrapeResponder(operations: router.buildResponder(), gate: gate),
      server: .http1(
        configuration: .init(idleTimeout: .seconds(configuration.idleTimeoutSeconds)),
        closingUnserved: UnservedConnections(
          listener: .scrape, metrics: metrics, clock: clock, logger: logger),
        closingStalled: configuration.settings.writeStalls(
          listener: .scrape, metrics: metrics, clock: clock, logger: logger)),
      configuration: .init(
        address: .hostname(address.host, port: address.port), availableConnectionsDelegate: limit),
      onServerRunning: { [acceptErrors] socket in
        await acceptErrors.watch(socket)
        await onListening(socket)
      },
      logger: logger)
  }
}

/// The node-local API's handler: the cached text.
struct LocalMetricsAPI: APIProtocol {
  let cache: ScrapeCache

  func getLocalMetrics(
    _ input: Operations.getLocalMetrics.Input
  ) async throws -> Operations.getLocalMetrics.Output {
    .ok(.init(body: .text_plain_version__0_period_0_period_4(HTTPBody(cache.text()))))
  }
}

/// One rendering of the metrics, kept for the cache interval: scrapes within it get the same text, and scrapes that
/// arrive together render it once.
final class ScrapeCache: Sendable {
  private struct Rendering {
    let at: Duration
    let text: String
  }

  private let interval: Duration
  private let elapsed: @Sendable () -> Duration
  private let render: @Sendable () -> String
  private let held = Mutex<Rendering?>(nil)

  init<C: Clock<Duration>>(seconds: Int64, uptime: C, render: @escaping @Sendable () -> String) {
    let start = uptime.now
    interval = .seconds(seconds)
    elapsed = { start.duration(to: uptime.now) }
    self.render = render
  }

  func text() -> String {
    let now = elapsed()
    return held.withLock { held in
      if let rendering = held, now - rendering.at < interval { return rendering.text }
      let text = render()
      held = Rendering(at: now, text: text)
      return text
    }
  }
}

/// Screens every request before the router sees it, the token first: a caller without the token learns nothing but
/// that it is required. Counts every answer, and logs each refusal's reason at most once per window.
final class ScrapeGate: Sendable {
  static let path = "/metrics"

  let token: ScrapeToken
  let metrics: MetricRegistry
  let clock: any WallClock
  let logger: Logger
  private let refusals: Mutex<EventWindow>

  init(token: ScrapeToken, metrics: MetricRegistry, clock: any WallClock, window: Int64, logger: Logger) {
    self.token = token
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
    refusals = Mutex(EventWindow(seconds: window))
  }

  /// `served` for a request the operation may answer, else the reason it is refused.
  func screen(_ request: Request) -> ScrapeResult {
    let credentials = request.headers[values: .authorization]
    guard credentials.count == 1, let presented = Self.bearer(credentials[0]) else { return .tokenRequired }
    guard token.accepts(presented) else { return .tokenMismatch }
    guard request.uri.path == Self.path else { return .notFound }
    guard request.method == .get else { return .methodNotAllowed }
    guard request.uri.query == nil else { return .queryNotAllowed }
    let length = request.headers[.contentLength]
    guard length == nil || length == "0", request.headers[.transferEncoding] == nil else {
      return .bodyNotAllowed
    }
    return .served
  }

  /// The credential of an `Authorization: Bearer` header; the scheme is case-insensitive.
  static func bearer(_ field: String) -> Substring? {
    let scheme = "bearer "
    guard field.count > scheme.count, field.prefix(scheme.count).lowercased() == scheme else { return nil }
    return field.dropFirst(scheme.count)
  }

  /// Counts `result`, the answer given, and logs it if it is a refusal not logged within the window.
  func record(_ result: ScrapeResult) {
    metrics.increment(MetricCatalog.metricsScrapesTotal, labels: [LabelValue(result)])
    guard result != .served else { return }
    let now = wholeSeconds(clock.now())
    guard let suppressed = refusals.withLock({ $0.admit(result.rawValue, at: now) }) else { return }
    logger.info(
      "metrics_scrape_refused", metadata: ["reason": "\(result.rawValue)", "suppressed": "\(suppressed)"])
  }

  /// The answer to a request refused for `result`: a fixed reason, nothing of the request or the process.
  static func refusal(_ result: ScrapeResult) -> Response {
    var headers: HTTPFields = [.contentType: "application/json; charset=utf-8"]
    let (status, reason): (HTTPResponse.Status, String) =
      switch result {
      case .tokenRequired, .tokenMismatch: (.unauthorized, "scrape_token_required")
      case .notFound: (.notFound, "not_found")
      case .methodNotAllowed: (.methodNotAllowed, "method_not_allowed")
      case .queryNotAllowed: (.badRequest, "query_not_allowed")
      case .bodyNotAllowed: (.badRequest, "body_not_allowed")
      case .notAcceptable: (.notAcceptable, "not_acceptable")
      case .served, .failed: (.internalServerError, "internal_error")
      }
    if status == .unauthorized { headers[.wwwAuthenticate] = "Bearer" }
    if status == .methodNotAllowed { headers[.allow] = "GET" }
    let body = (try? JSONEncoder().encode(Components.Schemas.Problem(reason: reason))) ?? Data()
    return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: body)))
  }
}

/// Screens a request, answers it through the node-local API's router if it passes, and counts the answer. Only the
/// metrics text passes through from the router: any other answer it gives is replaced by a fixed refusal.
struct ScrapeResponder: HTTPResponder {
  typealias Context = BasicRequestContext

  let operations: RouterResponder<BasicRequestContext>
  let gate: ScrapeGate

  func respond(to request: Request, context: Context) async throws -> Response {
    let screened = gate.screen(request)
    guard screened == .served else {
      gate.record(screened)
      return ScrapeGate.refusal(screened)
    }
    let result: ScrapeResult
    let response: Response
    do {
      response = try await operations.respond(to: request, context: context)
      result =
        switch response.status {
        case .ok: .served
        case .notAcceptable: .notAcceptable
        default: .failed
        }
    } catch {
      gate.record(.failed)
      return ScrapeGate.refusal(.failed)
    }
    gate.record(result)
    return result == .served ? response : ScrapeGate.refusal(result)
  }
}

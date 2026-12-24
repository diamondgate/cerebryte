import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import Logging
import NIOCore
import NIOPosix
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// One listener's errors accepting connections (docs/operations.md, "Accept errors"). Each is counted in
/// `listener_accept_errors_total` by its kind, and logged as `listener_accept_error` at most once per window of each
/// kind. A listener closed by one logs `listener_closed` with it as it closes: it cannot listen on the same socket
/// again, so its service ends, and its process stops for whatever supervises it to start it again.
public final class AcceptErrors: Sendable {
  /// Seconds between two `listener_accept_error` lines of one kind of one listener; the errors between are counted.
  static let logWindowSeconds: Int64 = 60
  /// The errnos NIO keeps a listening socket open on (`ServerSocketChannel.shouldCloseOnReadError` in NIOPosix):
  /// conditions that pass, a connection aborted in the listen queue, or descriptors or memory running short. On any
  /// other error but these and the one below, NIO closes the socket itself, and the listener with it; an error that is
  /// not an `IOError` also ends the server's accept loop.
  static let recoverableErrnos: Set<Int32> = [ECONNABORTED, EMFILE, ENFILE, ENOBUFS, ENOMEM]

  let listener: ListenerLabel
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger
  private let window = Mutex(EventWindow(seconds: AcceptErrors.logWindowSeconds))

  /// - Parameters:
  ///   - clock: wall time for the log's window.
  public init(listener: ListenerLabel, metrics: MetricRegistry, clock: any WallClock, logger: Logger) {
    self.listener = listener
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  /// Watches `listening`, the listener's socket, from the first place in its pipeline, so it sees every error before
  /// the server's handlers do. The server offers its socket only once it listens: an error it meets before, in the
  /// moment between, is not counted, though the server still logs it.
  public func watch(_ listening: any Channel) async {
    // Adding fails only on a socket already closed, which has nothing more to report.
    try? await listening.eventLoop.submit { [self] in
      try listening.pipeline.syncOperations.addHandler(AcceptErrorWatch(errors: self), position: .first)
    }
    .get()
  }

  static func kind(of error: any Error) -> AcceptErrorKind {
    #if os(macOS)
      // Checked by reading NIO and Hummingbird, not by a test: NIOFcntlFailedError's initializer is internal to NIO,
      // so no test can make one. NIO keeps the socket open on it, and on macOS the server's own handler stops it
      // before it reaches the accept loop. Elsewhere it reaches the loop, and the listener closes.
      if error is NIOFcntlFailedError { return .recoverable }
    #endif
    guard let error = error as? IOError, recoverableErrnos.contains(error.errnoCode) else { return .closing }
    return .recoverable
  }

  func record(_ error: any Error, kind: AcceptErrorKind) {
    metrics.increment(
      MetricCatalog.listenerAcceptErrorsTotal, labels: [LabelValue(listener), LabelValue(kind)])
    let now = wholeSeconds(clock.now())
    guard let suppressed = window.withLock({ $0.admit(kind.rawValue, at: now) }) else { return }
    var metadata = cause(error)
    metadata["kind"] = "\(kind.rawValue)"
    metadata["suppressed"] = "\(suppressed)"
    logger.log(level: kind == .closing ? .error : .warning, "listener_accept_error", metadata: metadata)
  }

  func recordClosed(by error: any Error) {
    logger.error("listener_closed", metadata: cause(error))
  }

  /// The listener, and `errno` for an `IOError`, else `error`, the error as NIO describes it.
  private func cause(_ error: any Error) -> Logger.Metadata {
    var metadata: Logger.Metadata = ["listener": "\(listener.rawValue)"]
    if let error = error as? IOError {
      metadata["errno"] = "\(error.errnoCode)"
    } else {
      metadata["error"] = "\(error)"
    }
    return metadata
  }
}

/// Records each error a listening socket meets in ``AcceptErrors``, and passes it on unchanged, so the server's
/// handlers act on it as they would without it. Once the socket closes after an error that closes it, records that
/// error as the cause; a socket closed after none, as when the process stops, records nothing.
final class AcceptErrorWatch: ChannelInboundHandler {
  typealias InboundIn = any Channel

  private let errors: AcceptErrors
  /// The first error met that closes the listener.
  private var closedBy: (any Error)?

  init(errors: AcceptErrors) { self.errors = errors }

  func errorCaught(context: ChannelHandlerContext, error: any Error) {
    let kind = AcceptErrors.kind(of: error)
    errors.record(error, kind: kind)
    if kind == .closing, closedBy == nil { closedBy = error }
    context.fireErrorCaught(error)
  }

  func channelInactive(context: ChannelHandlerContext) {
    if let closedBy { errors.recordClosed(by: closedBy) }
    context.fireChannelInactive()
  }
}

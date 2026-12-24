import CerebryteMetrics
import CerebryteTestSupport
import Hummingbird
import HummingbirdCore
import HummingbirdTesting
import Logging
import NIOCore
import NIOEmbedded
import ServiceLifecycle
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

// A listener's errors accepting connections, and the one that closes it (docs/operations.md, "Accept errors"): first
// the handler on its own, then on a listener's listening socket. No test makes the accept errors themselves: each is
// raised in the listening socket's pipeline as the socket raises one it meets accepting.

/// An error no accept meets, which closes a listener as any error but the recoverable ones does.
private struct ListenerFault: Error {}

/// The errors that pass the watch, and the socket's closing, as the server's handlers after it see them.
private final class PassedOn: ChannelInboundHandler {
  typealias InboundIn = Any

  var errors: [String] = []
  var isInactive = false

  func errorCaught(context: ChannelHandlerContext, error: any Error) { errors.append("\(error)") }

  func channelInactive(context: ChannelHandlerContext) { isInactive = true }
}

/// A listener's accept errors, counted in a registry of their own, logged to a log of their own.
private struct Errors {
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let clock = ManualClock(1_700_000_000)
  let log = CapturedLog()
  let errors: AcceptErrors

  init() {
    let log = self.log
    errors = AcceptErrors(
      listener: .scrape, metrics: metrics, clock: clock, logger: Logger(label: "test") { _ in log })
  }

  func counted(_ kind: String) -> Double? {
    metrics.value(MetricCatalog.listenerAcceptErrorsTotal, ["listener": "scrape", "kind": kind])
  }
}

/// A listening socket's pipeline with the watch first, active, as a listener's is once it listens.
private struct Listening {
  let channel = EmbeddedChannel()
  let passedOn = PassedOn()

  init(_ errors: AcceptErrors) throws {
    try channel.pipeline.syncOperations.addHandlers([AcceptErrorWatch(errors: errors), passedOn])
    try channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).wait()
  }

  func raise(_ code: Int32) { channel.pipeline.fireErrorCaught(IOError(errnoCode: code, reason: "accept")) }
}

/// The errors NIO keeps a listener open on are counted as recoverable, every other as closing, and each is passed on
/// unchanged to the server's handlers, which act on it as they would without the watch.
@Test(.timeLimit(.minutes(1))) func eachAcceptErrorIsCountedByWhetherTheListenerStaysOpen() throws {
  let errors = Errors()
  let listening = try Listening(errors.errors)
  let recoverable = [ECONNABORTED, EMFILE, ENFILE, ENOBUFS, ENOMEM]
  let closing = [EINVAL, ENOTSOCK, EOPNOTSUPP, EPROTO, EPERM]
  for code in recoverable + closing { listening.raise(code) }
  listening.channel.pipeline.fireErrorCaught(ListenerFault())
  #expect(errors.counted("recoverable") == Double(recoverable.count))
  #expect(errors.counted("closing") == Double(closing.count + 1))
  let raised = (recoverable + closing).map { "\(IOError(errnoCode: $0, reason: "accept"))" }
  #expect(listening.passedOn.errors == raised + ["\(ListenerFault())"])
}

/// Each kind is logged at most once per window, a recoverable error as a warning and a closing one as an error, so a
/// flood of recoverable errors does not hide the one that closes the listener; each line counts the errors of its
/// kind not logged since the last.
@Test(.timeLimit(.minutes(1))) func eachKindOfAcceptErrorIsLoggedOncePerWindow() throws {
  let errors = Errors()
  let listening = try Listening(errors.errors)
  listening.raise(ECONNABORTED)
  listening.raise(EMFILE)
  listening.raise(EINVAL)
  listening.channel.pipeline.fireErrorCaught(ListenerFault())
  #expect(
    errors.log.lines("listener_accept_error") == [
      ["listener": "scrape", "errno": "\(ECONNABORTED)", "kind": "recoverable", "suppressed": "0"],
      ["listener": "scrape", "errno": "\(EINVAL)", "kind": "closing", "suppressed": "0"],
    ])
  #expect(errors.log.levels("listener_accept_error") == [.warning, .error])

  errors.clock.advance(by: Double(AcceptErrors.logWindowSeconds) - 1)
  listening.raise(ENFILE)
  #expect(errors.log.lines("listener_accept_error").count == 2)
  errors.clock.advance(by: 1)
  listening.raise(ENOBUFS)
  listening.channel.pipeline.fireErrorCaught(ListenerFault())
  #expect(
    errors.log.lines("listener_accept_error").suffix(2) == [
      ["listener": "scrape", "errno": "\(ENOBUFS)", "kind": "recoverable", "suppressed": "2"],
      ["listener": "scrape", "error": "\(ListenerFault())", "kind": "closing", "suppressed": "1"],
    ])
}

/// A listener that closes after an error that closes it logs why, with the first such error: the process stops with
/// it. One that closes after none, as it does when the process stops, logs nothing. Either way the closing is passed on
/// to the server's handlers.
@Test(.timeLimit(.minutes(1))) func aListenerClosedByAnAcceptErrorLogsWhyItStops() throws {
  let errors = Errors()
  let closed = try Listening(errors.errors)
  closed.raise(ECONNABORTED)
  closed.raise(EINVAL)
  closed.raise(ENOTSOCK)
  #expect(errors.log.lines("listener_closed").isEmpty)
  try closed.channel.close().wait()
  #expect(closed.passedOn.isInactive)
  #expect(errors.log.lines("listener_closed") == [["listener": "scrape", "errno": "\(EINVAL)"]])
  #expect(errors.log.levels("listener_closed") == [.error])

  let stopped = try Listening(errors.errors)
  stopped.raise(ECONNABORTED)
  try stopped.channel.close().wait()
  #expect(stopped.passedOn.isInactive)
  #expect(errors.log.lines("listener_closed").count == 1)
}

extension Scene {
  /// The listener, run until `body` returns; `body` is given its listening socket once it listens.
  fileprivate func listening(
    _ body: (_ running: Task<Void, any Error>, _ socket: any Channel) async throws -> Void
  ) async throws {
    let configuration = ScrapeListener.Configuration(
      address: try ScrapeAddress(host: "127.0.0.1", port: 0),
      token: try ScrapeToken.loadOrCreate(inStateDirectory: state.path))
    let log = self.log
    let listening = Mutex<(any Channel)?>(nil)
    let application = try ScrapeListener.makeApplication(
      configuration: configuration, metrics: metrics, clock: clock, uptime: uptime,
      logger: Logger(label: "test") { _ in log },
      onListening: { socket in listening.withLock { $0 = socket } })
    let running = Task { try await application.run() }
    defer { running.cancel() }
    try await eventually { listening.withLock { $0 } != nil }
    try await body(running, try #require(listening.withLock { $0 }))
  }

  fileprivate func acceptErrors(_ kind: String) -> Double? {
    metrics.value(MetricCatalog.listenerAcceptErrorsTotal, ["listener": "scrape", "kind": kind])
  }
}

/// A recoverable accept error leaves the listener open and serving, counted and logged; stopped, it logs no reason
/// for stopping.
@Test(.timeLimit(.minutes(1))) func aRecoverableAcceptErrorLeavesTheListenerServing() async throws {
  let scene = try Scene()
  try await scene.listening { running, socket in
    socket.pipeline.fireErrorCaught(IOError(errnoCode: ECONNABORTED, reason: "accept"))
    try await eventually { scene.acceptErrors("recoverable") == 1 }
    let port = try #require(socket.localAddress?.port)
    let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    #expect(try await client.get("/metrics", headers: scene.authorized).status == .ok)
    try await client.shutdown()
    #expect(socket.isActive)
    #expect(scene.acceptErrors("closing") == nil)
    #expect(
      scene.log.lines("listener_accept_error") == [
        ["listener": "scrape", "errno": "\(ECONNABORTED)", "kind": "recoverable", "suppressed": "0"]
      ])
    running.cancel()
    _ = try? await value(of: running)
    #expect(!socket.isActive)
    #expect(scene.log.lines("listener_closed").isEmpty)
  }
}

/// An error that closes the listener is counted and logged, and the listener's service ends, so its process stops,
/// with a line that says why.
@Test(.timeLimit(.minutes(1))) func anAcceptErrorThatClosesTheListenerStopsItAndSaysWhy() async throws {
  let scene = try Scene()
  try await scene.listening { running, socket in
    socket.pipeline.fireErrorCaught(ListenerFault())
    await #expect(throws: ServiceGroupError.self) { try await value(of: running) }
    #expect(!socket.isActive)
    #expect(scene.acceptErrors("closing") == 1)
    #expect(
      scene.log.lines("listener_accept_error") == [
        ["listener": "scrape", "error": "\(ListenerFault())", "kind": "closing", "suppressed": "0"]
      ])
    #expect(scene.log.lines("listener_closed") == [["listener": "scrape", "error": "\(ListenerFault())"]])
    #expect(scene.log.levels("listener_closed") == [.error])
  }
}

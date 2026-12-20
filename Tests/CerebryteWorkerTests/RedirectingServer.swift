import Foundation
import Hummingbird
import Synchronization
import Testing

/// A server on a loopback port that answers `from` with a 307 to `to` on the same server, which answers `followed`,
/// and records the path of every request it takes.
final class RedirectingServer: Sendable {
  private let paths = Mutex<[String]>([])

  /// The paths of the requests it took, in order.
  var requests: [String] { paths.withLock { $0 } }

  /// Runs `body` with the server's address, `http://127.0.0.1:<port>`.
  func serving(
    from: String, to: String, _ body: @Sendable (String) async throws -> Void
  ) async throws {
    let router = Router()
    let server = self
    router.post(RouterPath(from)) { request, _ -> Response in
      server.record(request.uri.path)
      return Response(status: .temporaryRedirect, headers: [.location: to])
    }
    router.post(RouterPath(to)) { request, _ -> String in
      server.record(request.uri.path)
      return "followed"
    }
    // Bound to 127.0.0.1 itself: the live test framework binds `localhost`, which can resolve to ::1.
    let (ports, found) = AsyncStream.makeStream(of: Int?.self)
    let application = Application(
      router: router, configuration: .init(address: .hostname("127.0.0.1", port: 0)),
      onServerRunning: { channel in
        found.yield(channel.localAddress?.port)
        found.finish()
      })
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { try await application.runService(gracefulShutdownSignals: []) }
      var running = ports.makeAsyncIterator()
      let port = try #require(await running.next() ?? nil)
      try await body("http://127.0.0.1:\(port)")
      group.cancelAll()
    }
  }

  private func record(_ path: String) { paths.withLock { $0.append(path) } }
}

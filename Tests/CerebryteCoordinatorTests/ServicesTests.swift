import CerebryteCoordinator
import CerebryteTestSupport
import HummingbirdTesting
import Logging
import ServiceLifecycle
import Synchronization
import Testing

/// A service that notes it ran, then runs until the application stops.
private final class NotingService: Service {
  let ran = Mutex(false)

  func run() async throws {
    ran.withLock { $0 = true }
    try await gracefulShutdown()
  }
}

/// The services the application is given run beside the server and the sweep, and stop with them.
@Test(.timeLimit(.minutes(1))) func theApplicationRunsTheServicesItIsGiven() async throws {
  let coordinator = try Coordinator()
  let noting = NotingService()
  let application = try CoordinatorServer.makeApplication(
    queue: coordinator.queue, clockGuard: coordinator.clockGuard,
    alerts: alertSink(Logger(label: "test"), metrics: coordinator.queue.metrics),
    configuration: .init(port: 0), services: [noting])
  try await application.test(.live) { client in
    #expect(try await client.execute(uri: "/health", method: .get).status == .ok)
    try await eventually { noting.ran.withLock { $0 } }
  }
}

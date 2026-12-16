import CerebryteQueue
import Logging
import ServiceLifecycle

/// Runs the queue's sweep on an interval: spec expiry, node liveness and offer timeouts. A failed sweep is
/// logged and the next one retries, so a transient storage error does not stop the coordinator.
struct SweepService: Service {
  let queue: JobQueue
  let interval: Duration
  let logger: Logger

  func run() async {
    await cancelWhenGracefulShutdown {
      while (try? await Task.sleep(for: interval)) != nil {
        do throws(QueueRejection) {
          try await queue.sweep()
        } catch {
          logger.error("queue sweep failed", metadata: ["reason": "\(error.reason)"])
        }
      }
    }
  }
}

import CerebryteQueue
import Logging
import ServiceLifecycle

/// Runs the queue's sweep on an interval: spec expiry, node liveness and offer timeouts; then the sessions' sweep. A
/// failed sweep is logged and the next one retries, so a transient storage error does not stop the coordinator. The
/// interval is read before each wait, so a tuning that changes it applies from the next one.
struct SweepService<Sleeper: Clock<Duration>>: Service {
  let queue: JobQueue
  let sessions: SessionStore?
  let sleeper: Sleeper
  let logger: Logger

  func run() async {
    await cancelWhenGracefulShutdown {
      while (try? await sleeper.sleep(for: .seconds(queue.policy.sweepInterval))) != nil {
        do throws(QueueRejection) {
          try await queue.sweep()
        } catch {
          logger.error("queue sweep failed", metadata: ["reason": "\(error.reason)"])
        }
        sessions?.sweep()
      }
    }
  }
}

import CerebryteQueue
import Logging
import ServiceLifecycle

/// Runs the queue's sweep on an interval: spec expiry, node liveness and offer timeouts; then the sessions' sweep;
/// then the clock guard's checkpoint, which writes its mark when due. A failed sweep is logged and the next one
/// retries, so a transient storage error does not stop the coordinator. The interval is read before each wait, so a
/// tuning that changes it applies from the next one. The guard's mark is written once more as the coordinator stops.
/// While the clock refuses new work the queue's sweep is skipped: it would expire, lapse and fence against a clock
/// the guard does not trust, and nodes whose heartbeats are refused meanwhile would be taken for lost.
struct SweepService<Sleeper: Clock<Duration>>: Service {
  let queue: JobQueue
  let sessions: SessionStore?
  let clock: CoordinatorClock
  let sleeper: Sleeper
  let logger: Logger

  func run() async {
    await cancelWhenGracefulShutdown {
      while (try? await sleeper.sleep(for: .seconds(queue.policy.sweepInterval))) != nil {
        if !clock.refusesWork {
          do throws(QueueRejection) {
            try await queue.sweep()
          } catch {
            logger.error("queue sweep failed", metadata: ["reason": "\(error.reason)"])
          }
        }
        sessions?.sweep()
        clock.checkpoint()
      }
    }
    clock.flush()
  }
}

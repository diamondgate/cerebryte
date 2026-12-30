import CerebryteQueue
import CerebryteSessionServer
import Logging
import ServiceLifecycle

/// Runs the queue's sweep on an interval: spec expiry, node liveness and offer timeouts; then the sessions' sweep; then
/// the check of the gateway links against the roster held; then the clock guard's checkpoint, which writes its mark
/// when due. A failed sweep is logged and the next one retries, so a transient storage error does not stop the
/// coordinator. The interval is read before each wait, so a tuning that changes it applies from the next one. The
/// guard's mark is written once more as the coordinator stops.
/// The queue's sweep changes nothing while the clock refuses new work, but keeps what it reports current
/// (``JobQueue/sweep()``).
struct SweepService<Sleeper: Clock<Duration>>: Service {
  let queue: JobQueue
  let sessions: SessionStore?
  let clock: CoordinatorClock
  let sleeper: Sleeper
  let logger: Logger
  /// The gateway links checked again on each sweep, ending the routed sessions of one closed.
  var links: GatewayLinks? = nil

  func run() async {
    await cancelWhenGracefulShutdown {
      // A quarantine an earlier run left pending is carried out before anything else.
      await clock.carryOutQuarantine(queue: queue, sessions: sessions)
      while (try? await sleeper.sleep(for: .seconds(queue.policy.sweepInterval))) != nil {
        await clock.carryOutQuarantine(queue: queue, sessions: sessions)
        do throws(QueueRejection) {
          try await queue.sweep()
        } catch {
          logger.error("queue sweep failed", metadata: ["reason": "\(error.reason)"])
        }
        sessions?.sweep()
        links?.recheck { gateway, reason in sessions?.endRouted(to: gateway, reason) }
        clock.checkpoint()
      }
    }
    clock.flush()
  }
}

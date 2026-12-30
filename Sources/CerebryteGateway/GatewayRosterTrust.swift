import CerebryteSession
import CerebryteStorage

// The one use the gateway makes of the queue's module: the session table takes the roster it checks hellos under as
// a `RosterHolder.Trust`. Nothing of the queue runs in a gateway, and it opens no queue database.

extension HeldRoster {
  /// The roster held, as the session table checks hellos and sweeps sessions under it.
  var sessionTrust: RosterHolder.Trust {
    RosterHolder.Trust(roster: head, highestEpochSeen: highestEpochSeen)
  }
}

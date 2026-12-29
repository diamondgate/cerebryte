import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// A worker with no roster takes the whole chain from a reply, then the checkpoint naming its head, and builds a
/// verifier for the head; after a restart it loads the same.
@Test(.timeLimit(.minutes(1))) func aWorkerWithNoRosterTakesTheChainAndCheckpoint() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  #expect(roster.held == nil)
  #expect(roster.standing(at: Fleet.start) == .noRoster)
  #expect(!roster.permitsClaims(at: Fleet.start))

  let delivery = DeliveredRosters(
    rosters: [fleet.roster.encoded, second.encoded], rosterVersion: 2,
    checkpoint: try fleet.checkpoint(of: second))
  let moved = roster.receive(delivery)
  #expect(moved)
  #expect(roster.held?.head.contentHash == second.contentHash)
  #expect(roster.held?.checkpoint != nil)
  #expect(roster.verifier?.roster.contentHash == second.contentHash)
  #expect(roster.standing(at: Fleet.start) == .active)
  #expect(roster.permitsClaims(at: Fleet.start))
  #expect(roster.counters.adoptions == [.heartbeat: 2])
  let adopted = setup.log.entries("roster_adopted")
  #expect(adopted.map { $0.metadata["version"]?.description } == ["1", "2"])
  #expect(adopted.allSatisfy { $0.metadata["source"] == "heartbeat" })
  // The same delivery again changes nothing.
  let movedAgain = roster.receive(delivery)
  #expect(!movedAgain)
  #expect(roster.counters.adoptions == [.heartbeat: 2])
  #expect(setup.alerts.all.isEmpty)

  var restarted = setup.roster()
  try restarted.load()
  #expect(restarted.held?.head.contentHash == second.contentHash)
  #expect(restarted.held?.checkpoint != nil)
  #expect(restarted.verifier?.roster.contentHash == second.contentHash)
}

/// A roster already stored, as by another writer of the database, but newer than the one held, is held once a
/// delivery repeats it, and the checkpoint naming it is then taken: the worker does not wait for a restart.
@Test(.timeLimit(.minutes(1))) func aStoredRosterNewerThanTheOneHeldIsHeldOnItsRepeat() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let first = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: nil))
  #expect(first)
  var other = setup.roster()
  try other.load()
  let storedByOther = other.receive(
    DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: nil))
  #expect(storedByOther)
  #expect(roster.held?.head.rosterVersion == 1)

  let checkpoint = try fleet.checkpoint(of: second)
  let moved = roster.receive(
    DeliveredRosters(
      rosters: [fleet.roster.encoded, second.encoded], rosterVersion: 2, checkpoint: checkpoint))
  #expect(moved)
  #expect(roster.held?.head.contentHash == second.contentHash)
  #expect(roster.held?.checkpoint != nil)
  #expect(roster.verifier?.roster.contentHash == second.contentHash)
  let caughtUp = setup.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }
  #expect(caughtUp.map { $0.metadata["version"]?.description } == ["2"])
  // Once held, the same delivery changes nothing, and the store, no further ahead, isn't read again: a stored roster
  // that would now fail its load goes unnoticed until a restart reads it.
  try tamperStoredRoster(setup, "UPDATE rosters SET issued_at = issued_at + 1 WHERE version = 1")
  let movedAgain = roster.receive(
    DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: checkpoint))
  #expect(!movedAgain)
  #expect(setup.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.count == 1)
  #expect(setup.log.entries("roster_load_failed").isEmpty)
  #expect(setup.alerts.all.isEmpty)
}

/// A checkpoint already stored, by another writer of the database, but newer than the one held, is held once a
/// delivery repeats it: the worker does not go stale waiting for a restart or a newer checkpoint.
@Test(.timeLimit(.minutes(1))) func aStoredCheckpointNewerThanTheOneHeldIsHeldOnItsRepeat() throws {
  let fleet = try Fleet()
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let older = try fleet.checkpoint(of: fleet.roster, issuedAt: Fleet.start - 100)
  let first = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: older))
  #expect(first)
  #expect(roster.held?.checkpoint?.issuedAt == Fleet.start - 100)
  let newer = try fleet.checkpoint(of: fleet.roster, issuedAt: Fleet.start)
  var other = setup.roster()
  try other.load()
  // `receive` answers whether the head moved, which a checkpoint never moves.
  _ = other.receive(DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: newer))
  #expect(other.held?.checkpoint?.issuedAt == Fleet.start)

  _ = roster.receive(DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: newer))
  #expect(roster.held?.checkpoint?.issuedAt == Fleet.start)
  #expect(roster.held?.checkpoint?.encoded == newer)
  #expect(setup.alerts.all.isEmpty)
  // An older checkpoint delivered again never takes its place.
  _ = roster.receive(DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: older))
  #expect(roster.held?.checkpoint?.issuedAt == Fleet.start)
}

/// The stored checkpoint of a roster older than the head held, delivered again, is passed over as it is at start:
/// neither held nor refused nor counted.
@Test(.timeLimit(.minutes(1))) func aStoredCheckpointOfAnOlderRosterIsPassedOverOnItsRepeat() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let first = try fleet.checkpoint(of: fleet.roster)
  _ = roster.receive(DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: first))
  _ = roster.receive(DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: nil))
  #expect(roster.held?.head.rosterVersion == 2)
  #expect(roster.held?.checkpoint == nil)

  for _ in 0..<3 {
    _ = roster.receive(DeliveredRosters(rosters: [], rosterVersion: 2, checkpoint: first))
  }
  #expect(roster.held?.checkpoint == nil)
  #expect(roster.counters.checkpointRejections.isEmpty)
  #expect(setup.log.entries("roster_checkpoint_delivery_refused").isEmpty)
}

/// A delivery that repeats a stored roster and then carries a new one holds the stored roster first, so the new one
/// chains onto it and is adopted rather than refused as stale.
@Test(.timeLimit(.minutes(1))) func aStoredRosterIsCaughtUpBeforeANewOneInTheSameDelivery() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let third = try fleet.successor(of: second) { $0.identities[0].labels = ["third"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let first = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: nil))
  #expect(first)
  var other = setup.roster()
  try other.load()
  let storedByOther = other.receive(
    DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: nil))
  #expect(storedByOther)

  let moved = roster.receive(
    DeliveredRosters(rosters: [second.encoded, third.encoded], rosterVersion: 3, checkpoint: nil))
  #expect(moved)
  #expect(roster.held?.head.contentHash == third.contentHash)
  #expect(roster.counters.adoptions == [.heartbeat: 2])
  let adopted = setup.log.entries("roster_adopted").map {
    [$0.metadata["version"]?.description, $0.metadata["source"]?.description]
  }
  // The log is shared with the other writer, whose own adoption of the second roster comes second.
  #expect(adopted == [["1", "heartbeat"], ["2", "heartbeat"], ["2", "store"], ["3", "heartbeat"]])
  #expect(setup.alerts.all.isEmpty)
}

/// A stored chain ahead of the roster held that fails its load is logged, and the roster held is kept.
@Test(.timeLimit(.minutes(1))) func aStoredChainThatFailsItsLoadIsLoggedAndTheRosterHeldIsKept() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let first = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: nil))
  #expect(first)
  var other = setup.roster()
  try other.load()
  let storedByOther = other.receive(
    DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: nil))
  #expect(storedByOther)
  try tamperStoredRoster(setup, "UPDATE rosters SET issued_at = issued_at + 1 WHERE version = 2")

  let moved = roster.receive(DeliveredRosters(rosters: [second.encoded], rosterVersion: 2, checkpoint: nil))
  #expect(!moved)
  #expect(roster.held?.head.contentHash == fleet.roster.contentHash)
  let failed = setup.log.entries("roster_load_failed")
  #expect(failed.count == 1)
  #expect(failed.first?.metadata["version"]?.description == "2")
  #expect(failed.first?.metadata["reason"]?.description == "stored_columns_disagree")
  #expect(failed.first?.metadata["source"]?.description == "store")
  #expect(setup.log.entries("roster_adopted").filter { $0.metadata["source"] == "store" }.isEmpty)
}

/// Changes a stored roster's row past the table's append-only trigger, as only damage to the file could.
private func tamperStoredRoster(_ setup: RosterSetup, _ update: StaticString) throws {
  try setup.database.withConnection { connection in
    try connection.execute("DROP TRIGGER rosters_no_update")
    try connection.execute(update)
  }
}

/// A reply carries at most a budget of rosters: the worker takes what it carries, and the checkpoint only once it
/// holds the roster the checkpoint names.
@Test(.timeLimit(.minutes(1))) func aPartialDeliveryIsKeptAndItsCheckpointWaits() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let third = try fleet.successor(of: second) { $0.identities[0].labels = ["third"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let checkpoint = try fleet.checkpoint(of: third)
  let partial = roster.receive(
    DeliveredRosters(
      rosters: [fleet.roster.encoded, second.encoded], rosterVersion: 3, checkpoint: checkpoint))
  #expect(partial)
  #expect(roster.held?.head.rosterVersion == 2)
  #expect(roster.held?.checkpoint == nil)
  #expect(roster.counters.checkpointRejections.isEmpty)
  let rest = roster.receive(
    DeliveredRosters(rosters: [third.encoded], rosterVersion: 3, checkpoint: checkpoint))
  #expect(rest)
  #expect(roster.held?.head.rosterVersion == 3)
  #expect(roster.held?.checkpoint != nil)
  #expect(roster.verifier?.roster.rosterVersion == 3)
}

/// What the worker adopts, or refuses, is counted, logged and raised under where it came from: the directory, read
/// before a session with the coordinator opens, or a heartbeat's reply.
@Test(.timeLimit(.minutes(1))) func aDeliveryIsCountedUnderTheSourceItCameFrom() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let third = try fleet.successor(of: second) { $0.identities[0].labels = ["third"] }
  let fourth = try fleet.successor(of: third) { $0.identities[0].labels = ["fourth"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  _ = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded, second.encoded], rosterVersion: 2, checkpoint: nil),
    from: .directory)
  _ = roster.receive(DeliveredRosters(rosters: [third.encoded], rosterVersion: 3, checkpoint: nil))
  #expect(roster.counters.adoptions == [.directory: 2, .heartbeat: 1])
  #expect(
    setup.log.entries("roster_adopted").map { $0.metadata["source"]?.description }
      == ["directory", "directory", "heartbeat"])
  // The fifth, with the fourth missing: a gap in the chain.
  let fifth = try fleet.successor(of: fourth) { $0.identities[0].labels = ["fifth"] }
  _ = roster.receive(
    DeliveredRosters(rosters: [fifth.encoded], rosterVersion: 5, checkpoint: nil), from: .directory)
  let reason = try #require(
    setup.log.entries("roster_delivery_refused").first?.metadata["reason"]?.description)
  #expect(roster.counters.rejections == [.directory: [reason: 1]])
  #expect(setup.log.entries("roster_delivery_refused").map { $0.metadata["source"] } == ["directory"])
  #expect(setup.alerts.all == [.rosterRefused(reason: reason, claimedVersion: 5, source: .directory)])
}

/// A roster missing from the chain leaves the worker on what it holds: the refusal is counted and logged, and
/// raised once, since a key the roster names signed the roster it skipped to.
@Test(.timeLimit(.minutes(1))) func aGapInTheChainIsKeptAndLogged() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let third = try fleet.successor(of: second) { $0.identities[0].labels = ["third"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let gap = DeliveredRosters(
    rosters: [fleet.roster.encoded, third.encoded], rosterVersion: 3, checkpoint: nil)
  let first = roster.receive(gap)
  #expect(first)
  #expect(roster.held?.head.rosterVersion == 1)
  let again = roster.receive(gap)
  #expect(!again)
  #expect(roster.held?.head.rosterVersion == 1)
  let refusals = setup.log.entries("roster_delivery_refused")
  #expect(refusals.count == 2)
  let reason = try #require(refusals.first?.metadata["reason"]?.description)
  #expect(roster.counters.rejections == [.heartbeat: [reason: 2]])
  #expect(setup.alerts.all == [.rosterRefused(reason: reason, claimedVersion: 3, source: .heartbeat)])
}

/// A worker older than a roster asks for stays on the roster it holds and says which versions disagree.
@Test(.timeLimit(.minutes(1))) func aRosterForANewerEngineIsRefusedAndBothVersionsAreLogged() throws {
  let fleet = try Fleet()
  var next = fleet.roster.document
  next.version = 2
  next.previousHash = fleet.roster.contentHash
  next.minimumEngineVersion = "999.0.0"
  let newer = try fleet.signByDevelopmentKey(
    .roster, body: fleet.encode(next), audience: RosterVerifier.audience)
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  _ = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded, newer], rosterVersion: 2, checkpoint: nil))
  #expect(roster.held?.head.rosterVersion == 1)
  let refusal = try #require(setup.log.entries("roster_delivery_refused").first)
  #expect(refusal.metadata["reason"] == "engine_too_old")
  #expect(
    refusal.metadata["detail"]?.description
      == "the roster needs engine 999.0.0 or later; this engine is \(CerebryteVersion.current)")
}

/// Two rosters with valid signatures at one version: a fork, raised every time it is delivered.
@Test(.timeLimit(.minutes(1))) func aForkIsRaisedEveryTime() throws {
  let fleet = try Fleet()
  let second = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["second"] }
  let otherSecond = try fleet.successor(of: fleet.roster) { $0.identities[0].labels = ["other"] }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  _ = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded, second.encoded], rosterVersion: 2, checkpoint: nil))
  for _ in 1...2 {
    let moved = roster.receive(
      DeliveredRosters(rosters: [otherSecond.encoded], rosterVersion: 2, checkpoint: nil))
    #expect(!moved)
  }
  let fork = WorkerAlert.rosterForkDetected(
    version: 2, held: second.contentHash.lowercaseHex, published: otherSecond.contentHash.lowercaseHex)
  #expect(setup.alerts.all.filter { $0 == fork }.count == 2)
  #expect(roster.held?.head.contentHash == second.contentHash)

  // A checkpoint of the other roster is a fork too.
  _ = roster.receive(
    DeliveredRosters(rosters: [], rosterVersion: 2, checkpoint: try fleet.checkpoint(of: otherSecond)))
  #expect(setup.alerts.all.filter { $0 == fork }.count == 3)
  #expect(setup.alerts.all.contains(.rosterCheckpointRefused(reason: "roster_mismatch", source: .heartbeat)))
  #expect(roster.held?.checkpoint == nil)
}

/// Every reply carries the newest checkpoint until a newer one, so an expired one is relayed for as long as no
/// vault signs another: a copy of a genuine checkpoint, logged and counted, never raised.
@Test(.timeLimit(.minutes(1))) func anExpiredRelayedCheckpointIsCountedNotRaised() throws {
  let fleet = try Fleet()
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let checkpoint = try fleet.checkpoint(of: fleet.roster, lifetime: 300)
  fleet.clock.advance(by: 300 + 121)
  _ = roster.receive(
    DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: checkpoint))
  #expect(roster.held?.head.rosterVersion == 1)
  #expect(roster.held?.checkpoint == nil)
  #expect(roster.counters.checkpointRejections == [.heartbeat: ["expired": 1]])
  #expect(
    setup.log.entries("roster_checkpoint_delivery_refused").map { $0.metadata["reason"] } == ["expired"])
  #expect(setup.alerts.all.isEmpty)
  #expect(!roster.permitsClaims(at: fleet.clock.unixSeconds))
}

/// Claims stop once no checkpoint names the roster within 24 hours; each bound is raised once as it is crossed.
@Test(.timeLimit(.minutes(1))) func staleRostersStopClaimsAndAreRaisedOncePerCrossing() throws {
  let fleet = try Fleet()
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let issued = fleet.clock.unixSeconds
  _ = roster.receive(
    DeliveredRosters(
      rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: try fleet.checkpoint(of: fleet.roster)))
  for (now, permits, alerts) in [
    (issued + 900, true, [WorkerAlert]()),
    (issued + 901, true, [.rosterStale(ageSeconds: 901, boundSeconds: 900)]),
    (issued + 902, true, []), (issued + 86_400, true, []),
    (issued + 86_401, false, [.rosterStale(ageSeconds: 86_401, boundSeconds: 86_400)]),
    (issued + 86_402, false, []),
  ] {
    let before = setup.alerts.all.count
    roster.raiseStaleness(at: now)
    #expect(roster.permitsClaims(at: now) == permits, "at \(now - issued)")
    #expect(Array(setup.alerts.all.dropFirst(before)) == alerts, "at \(now - issued)")
  }
}

/// The roster must list this node under the key pinned at init, and active, before it claims; a key that differs
/// is raised once per roster.
@Test(.timeLimit(.minutes(1))) func theNodeClaimsOnlyUnderItsPinnedKeyWhileActive() throws {
  let fleet = try Fleet()
  let otherKey = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  let rekeyed = try fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].identityKey.publicKey = otherKey
    }
  }
  let suspended = try fleet.successor(of: rekeyed) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].identityKey.publicKey = fleet.key(Fleet.mac).publicKey.rawRepresentation
      document.identities[index].status = .suspended
    }
  }
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  let checkpointed = { (head: VerifiedRoster) in
    DeliveredRosters(
      rosters: [], rosterVersion: head.rosterVersion, checkpoint: try fleet.checkpoint(of: head))
  }
  _ = roster.receive(DeliveredRosters(rosters: [fleet.roster.encoded], rosterVersion: 1, checkpoint: nil))
  _ = roster.receive(try checkpointed(fleet.roster))
  #expect(roster.standing(at: Fleet.start) == .active)

  _ = roster.receive(DeliveredRosters(rosters: [rekeyed.encoded], rosterVersion: 2, checkpoint: nil))
  _ = roster.receive(try checkpointed(rekeyed))
  #expect(roster.standing(at: Fleet.start) == .keyMismatch)
  #expect(!roster.permitsClaims(at: Fleet.start))
  _ = roster.receive(try checkpointed(rekeyed))
  #expect(setup.alerts.all == [.identityKeyMismatch(rosterVersion: 2)])

  _ = roster.receive(DeliveredRosters(rosters: [suspended.encoded], rosterVersion: 3, checkpoint: nil))
  _ = roster.receive(try checkpointed(suspended))
  #expect(roster.standing(at: Fleet.start) == .notActive)
  #expect(!roster.permitsClaims(at: Fleet.start))

  var stranger = setup.roster(identity: NodeIdentity(nodeID: "mac-9", signingKey: fleet.key(Fleet.mac)))
  try stranger.load()
  #expect(stranger.standing(at: Fleet.start) == .notInRoster)
  #expect(setup.alerts.all == [.identityKeyMismatch(rosterVersion: 2)])
}

/// Bytes that are no signed object are refused before any signature: counted and logged, never raised.
@Test(.timeLimit(.minutes(1))) func junkIsCountedNotRaised() throws {
  let fleet = try Fleet()
  let setup = try RosterSetup(fleet)
  var roster = setup.roster()
  try roster.load()
  _ = roster.receive(DeliveredRosters(rosters: [Data([1, 2, 3])], rosterVersion: 1, checkpoint: Data([4])))
  #expect(roster.held == nil)
  #expect(roster.counters.rejections[.heartbeat]?.values.reduce(0, +) == 1)
  #expect(setup.alerts.all.isEmpty)
}

/// A worker database, the roster store on it, and what the worker logged and raised.
struct RosterSetup {
  let fleet: Fleet
  let database: Database
  let log = CapturedLog()
  let alerts = CapturedAlerts()

  init(_ fleet: Fleet) throws {
    self.fleet = fleet
    database = try inMemoryWorkerDatabase()
  }

  func roster(identity: NodeIdentity? = nil) -> WorkerRoster {
    WorkerRoster(
      store: RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock),
      identity: identity ?? fleet.nodeIdentity(), replayStore: SQLiteReplayStore(database: database),
      clock: fleet.clock, alerts: alerts.sink, logger: log.logger)
  }
}

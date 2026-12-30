import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue
@testable import CerebryteStorage

/// A coordinator database with the replay store, the clock's mark and the request floors only, before the queue:
/// opening it as the coordinator's migrates it, taking a snapshot first. The mark and the floors are in it as a
/// restore never drops them.
private let replayOnly = DatabaseKind(
  name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
  migrations: [SQLiteReplayStore.migrations, ClockMarkStore.migrations, RequestFloorStore.migrations].flatMap
  { $0 })

/// A state directory whose newest snapshot predates `spec`: the replay-only database, upgraded (which
/// snapshots it), then `spec` submitted and run to success. Returns the heartbeat the node sent meanwhile.
private func stateDirectoryAfterRunning(
  _ spec: Data, fleet: Fleet, before restore: (Database) throws -> Void = { _ in }
) async throws -> (TemporaryDirectory, heartbeat: Data) {
  let directory = try TemporaryDirectory()
  let now = fleet.clock.unixSeconds
  do { _ = try StateDatabase.open(replayOnly, in: directory.path, at: now) }
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: now)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  guard case .created(let job) = try await queue.submit(spec) else { throw HarnessError.notCreated }
  let heartbeat = try fleet.heartbeat()
  _ = try await queue.heartbeat(heartbeat)
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  guard case .offer(let offer) = try await queue.claim(try fleet.claim()) else { throw HarnessError.noOffer }
  _ = try await queue.start(try fleet.start(job.jobID, attempt: offer.attempt), jobID: job.jobID, attempt: 1)
  _ = try await queue.report(
    try fleet.result(job.jobID, attempt: 1, outcome: .succeeded), jobID: job.jobID, attempt: 1)
  try restore(database)
  return (directory, heartbeat)
}

/// Restores the newest snapshot and reopens the queue on it.
private func restoring(
  _ directory: TemporaryDirectory, fleet: Fleet, alerts: @escaping @Sendable (QueueAlert) -> Void = { _ in }
) throws -> (Database, JobQueue) {
  fleet.clock.advance(by: 10)
  let result = try Snapshots.restore(
    CoordinatorDatabase.kind, in: directory.path, snapshot: nil, at: fleet.clock.unixSeconds,
    trust: fleet.fleetTrust)
  #expect(result.restored.hasSuffix("-pre-migration.sqlite"))
  // Reopening migrates the restored database again, snapshotting it first.
  fleet.clock.advance(by: 10)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
    metrics: .forTests(),
    alerts: alerts)
  return (database, queue)
}

private func resubmitAfterRestoring(_ spec: Data, in directory: TemporaryDirectory, fleet: Fleet) async throws
{
  let (database, queue) = try restoring(directory, fleet: fleet)
  // The restored database never saw the job, but the object stays spent.
  await expectRejection(.object(.replayed)) { try await queue.submit(spec) }
  #expect(try database.withConnection { try $0.row("SELECT count(*) FROM jobs") { try $0.integer(0) } } == 0)
}

@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheReplayRecordsOfObjectsAcceptedSince() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec()
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet)
  try await resubmitAfterRestoring(spec, in: directory, fleet: fleet)
}

@Test(.timeLimit(.minutes(1))) func aRestoreKeepsTheReplayRecordsOfEveryObjectTypeNotOnlyJobSpecs()
  async throws
{
  let fleet = try Fleet()
  let (directory, heartbeat) = try await stateDirectoryAfterRunning(try fleet.jobSpec(), fleet: fleet)
  let (_, queue) = try restoring(directory, fleet: fleet)
  // No job holds a heartbeat's unique id: only the carried replay record keeps it spent.
  await expectRejection(.object(.replayed)) { try await queue.heartbeat(heartbeat) }
}

@Test(.timeLimit(.minutes(1))) func aRestoreHoldsEveryJobsUniqueIDEvenWithoutItsReplayRecord() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec()
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet) { database in
    // Only the job itself is left to say the object was accepted.
    try database.withConnection { try $0.run("DELETE FROM replay_entries") }
  }
  try await resubmitAfterRestoring(spec, in: directory, fleet: fleet)
}

@Test(.timeLimit(.minutes(1))) func aRestoreHoldsNothingForAJobWhoseSpecHasExpired() async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec(lifetime: 300)
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet)
  // Past the spec's expiry and the clock tolerance: a copy would be refused as expired anyway.
  fleet.clock.advance(by: 300 + Double(SignedObjectVerifier.clockTolerance))
  let (database, _) = try restoring(directory, fleet: fleet)
  let uniqueID = try SignedObject(parsing: spec).header.uniqueID.bytes
  #expect(
    try database.withConnection {
      try $0.row("SELECT count(*) FROM replay_entries WHERE unique_id = ?1", [.blob(uniqueID)]) {
        try $0.integer(0)
      }
    } == 0)
}

/// A job's hold lasts through the whole second its spec can last pass freshness, as its replay record would.
@Test(.timeLimit(.minutes(1)), arguments: [Int64(0), 1])
func aRestoreHoldsAJobThroughTheLastSecondItsSpecCanPassFreshness(secondsPast: Int64) async throws {
  let fleet = try Fleet()
  let spec = try fleet.jobSpec(lifetime: 300)
  let (directory, _) = try await stateDirectoryAfterRunning(spec, fleet: fleet) { database in
    try database.withConnection { try $0.run("DELETE FROM replay_entries") }
  }
  let header = try SignedObject(parsing: spec).header
  // `restoring` moves the clock on 10 s before it restores.
  let restoreAt = header.expiresAt + SignedObjectVerifier.clockTolerance + secondsPast
  fleet.clock.advance(by: Double(restoreAt - 10 - fleet.clock.unixSeconds))
  let (database, _) = try restoring(directory, fleet: fleet)
  #expect(
    try database.withConnection {
      try $0.row("SELECT count(*) FROM replay_entries WHERE unique_id = ?1", [.blob(header.uniqueID.bytes)]) {
        try $0.integer(0)
      }
    } == (secondsPast == 0 ? 1 : 0))
}

/// A restore forgets the starts acknowledged after its snapshot (docs/operations.md, "Coordinator state").
@Test(.timeLimit(.minutes(1))) func aResultForAStartTheRestoreForgotIsRefusedAndRaisesAViolation()
  async throws
{
  let fleet = try Fleet()
  let directory = try TemporaryDirectory()
  let offer: Offer
  do {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    _ = try await queue.submit(try fleet.jobSpec())
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    guard case .offer(let offered) = try await queue.claim(try fleet.claim()) else {
      throw HarnessError.noOffer
    }
    offer = offered
    // The snapshot an upgrade would take, with the offer standing; the start comes after it.
    fleet.clock.advance(by: 1)
    _ = try database.withConnection {
      try Snapshots.take(
        of: $0, kind: CoordinatorDatabase.kind, in: directory.path, label: "pre-migration",
        at: fleet.clock.unixSeconds)
    }
    _ = try await queue.start(try fleet.start(offer.jobID, attempt: 1), jobID: offer.jobID, attempt: 1)
  }
  let alerts = AlertLog()
  let (_, queue) = try restoring(directory, fleet: fleet, alerts: alerts.record)
  await expectRejection(.outcomeNotAllowed) {
    try await queue.report(
      try fleet.result(offer.jobID, attempt: 1, outcome: .succeeded), jobID: offer.jobID, attempt: 1)
  }
  #expect(alerts.all == [.startedWithoutAcknowledgment(node: Fleet.mac, jobID: offer.jobID, attempt: 1)])
}

/// A restore reverts the tuning to the snapshot's chain head; the objects applied since stay spent.
@Test(.timeLimit(.minutes(1))) func aRestoreRevertsTheTuningToTheSnapshotsChainHead() async throws {
  let fleet = try Fleet()
  let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
  let roster = RosterHolder(fleet: fleet.fleetTrust, RosterHolder.Trust(roster: bounded, highestEpochSeen: 1))
  let directory = try TemporaryDirectory()
  // The second release, with the clock's mark a restore never drops.
  let secondRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: [
      SQLiteReplayStore.migrations, Array(CoordinatorDatabase.queueMigrations.prefix(2)),
      ClockMarkStore.migrations,
    ].flatMap { $0 })
  do { _ = try StateDatabase.open(secondRelease, in: directory.path, at: fleet.clock.unixSeconds) }
  let first = try fleet.tuning(settings { $0.queuedLimit = 40 })
  do {
    // Upgrading snapshots the database before any tuning.
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    let queue = JobQueue(
      database: database, roster: roster, clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    #expect(try await queue.tune(first).effective.queuedLimit == 40)
  }
  fleet.clock.advance(by: 10)
  _ = try Snapshots.restore(
    CoordinatorDatabase.kind, in: directory.path, snapshot: nil, at: fleet.clock.unixSeconds,
    trust: fleet.fleetTrust)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  let queue = JobQueue(
    database: database, roster: roster, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  let state = try await queue.schedulingState(for: Fleet.laptop)
  #expect(state.tuning == nil)
  #expect(state.effective.queuedLimit == 20)
  await expectRejection(.object(.replayed)) { try await queue.tune(first) }
  #expect(
    try await queue.tune(try fleet.tuning(settings { $0.queuedLimit = 50 })).effective.queuedLimit == 50)
}

/// After a restore, the policy is compared with the restored database's last event. A roster whose bounds
/// differ from that event's, moving nothing, is recorded, so a later default change is logged as such.
@Test(.timeLimit(.minutes(1))) func aRestoreUnderNewerBoundsRecordsThemAtTheNextRefresh() async throws {
  let fleet = try Fleet()
  let narrow = try fleet.successor(of: fleet.roster) {
    $0.scheduling = SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 60))
  }
  let roster = RosterHolder(fleet: fleet.fleetTrust, RosterHolder.Trust(roster: narrow, highestEpochSeen: 1))
  let directory = try TemporaryDirectory()
  do {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    try await JobQueue(
      database: database, roster: roster, clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests()
    )
    .sweep()
    fleet.clock.advance(by: 1)
    _ = try database.withConnection {
      try Snapshots.take(
        of: $0, kind: CoordinatorDatabase.kind, in: directory.path, label: "pre-migration",
        at: fleet.clock.unixSeconds)
    }
  }
  let wide = try fleet.successor(of: narrow) {
    $0.scheduling = SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300))
  }
  roster.replace(with: RosterHolder.Trust(roster: wide, highestEpochSeen: 1))
  fleet.clock.advance(by: 10)
  _ = try Snapshots.restore(
    CoordinatorDatabase.kind, in: directory.path, snapshot: nil, at: fleet.clock.unixSeconds,
    trust: fleet.fleetTrust)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
  try await JobQueue(
    database: database, roster: roster, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests()
  )
  .sweep()
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 70
  let restarted = JobQueue(
    database: database, roster: roster, clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests(),
    policy: try QueuePolicy(tuning))
  try await restarted.sweep()
  let events = try database.withConnection { connection in
    try connection.rows("SELECT reason, setting FROM scheduling_policy_events ORDER BY sequence") {
      [try $0.text(0), try $0.optionalText(1)]
    }
  }
  #expect(
    events == [
      ["baseline", nil], ["bounds_recorded", nil], ["engine_default_changed", "offer_timeout_seconds"],
    ])
}

// MARK: - Rosters carried forward

/// A coordinator database holding versions 1 and 2 when snapshotted, then `newer` more and a checkpoint of the
/// last.
private struct RosterRestore {
  let fleet: Fleet
  let directory: TemporaryDirectory
  let rosters: [VerifiedRoster]
  /// The checkpoint of the newest roster, adopted after the snapshot.
  let checkpoint: Data
  let snapshot: String

  init(trust: Fleet.Trust = .development, newer: UInt64 = 1) throws {
    let fleet = try Fleet(trust: trust)
    let directory = try TemporaryDirectory()
    var chain = [fleet.roster]
    for version in 2...(2 + newer) {
      chain.append(
        try fleet.successor(of: chain[chain.count - 1]) { $0.minimumEngineVersion = "0.0.\(version)" })
    }
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
    var held = store.adopt(sequence: chain.prefix(2).map(\.encoded), onto: nil).held
    held = try store.adoptCheckpoint(try fleet.checkpoint(of: chain[1]), onto: try #require(held))
    fleet.clock.advance(by: 1)
    snapshot = try database.withConnection {
      try Snapshots.take(
        of: $0, kind: CoordinatorDatabase.kind, in: directory.path, label: "manual",
        at: fleet.clock.unixSeconds)
    }
    fleet.clock.advance(by: 1)
    held = store.adopt(sequence: chain.dropFirst(2).map(\.encoded), onto: held).held
    let checkpoint = try fleet.checkpoint(of: chain[chain.count - 1])
    _ = try store.adoptCheckpoint(checkpoint, onto: try #require(held))
    self.checkpoint = checkpoint
    self.fleet = fleet
    self.directory = directory
    rosters = chain
  }

  func restore() throws -> RosterCarry? {
    fleet.clock.advance(by: 10)
    return try Snapshots.restore(
      CoordinatorDatabase.kind, in: directory.path, snapshot: snapshot, at: fleet.clock.unixSeconds,
      trust: fleet.fleetTrust
    ).rosters
  }

  func load() throws -> RosterLoad {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    return try RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock).load()
  }

  /// Rewrites the live database's row for `version`, as a tamperer would, with the guards out of the way.
  func tamper(version: Int64, object: Data) throws {
    let database = try StateDatabase.open(
      CoordinatorDatabase.kind, in: directory.path, at: fleet.clock.unixSeconds)
    try database.withConnection { connection in
      try connection.execute("DROP TRIGGER rosters_no_update")
      try connection.run(
        "UPDATE rosters SET object = ?1 WHERE version = ?2", [.blob(object), .integer(version)])
    }
  }
}

@Test(.timeLimit(.minutes(1))) func aRestoreCarriesNewerRostersAndTheCheckpointForward() throws {
  let restore = try RosterRestore(trust: .production)
  let carry = try restore.restore()
  #expect(carry == RosterCarry(versions: [3], checkpointCarried: true, stopped: nil))
  let loaded = try restore.load()
  #expect(loaded.held?.head.contentHash == restore.rosters[2].contentHash)
  #expect(loaded.held?.checkpoint?.rosterVersion == 3)
  #expect(loaded.chainLength == 3)
}

@Test(.timeLimit(.minutes(1))) func aRestoreStopsCarryingAtARosterThatDoesNotReverify() throws {
  // Version 3 is tampered with; version 4 after it is genuine, and not carried either.
  let restore = try RosterRestore(newer: 2)
  var tampered = restore.rosters[2].encoded
  tampered[tampered.count - 10] ^= 0x01
  try restore.tamper(version: 3, object: tampered)
  let carry = try restore.restore()
  #expect(carry?.versions == [])
  #expect(carry?.stopped == RosterLoadError(version: 3, reason: .refused(.object(.invalidSignature))))
  // The newer checkpoint names a roster not carried, so the restored one stays.
  #expect(carry?.checkpointCarried == false)
  let loaded = try restore.load()
  #expect(loaded.held?.head.rosterVersion == 2)
  #expect(loaded.held?.checkpoint?.rosterVersion == 2)
}

/// The recovery operations.md gives for a chain that fails at start: restore a snapshot, then publish the
/// genuine rosters from where carrying stopped. Nothing the restore did not carry stays spent.
@Test(.timeLimit(.minutes(1))) func theRostersARestoreDidNotCarryCanBePublishedAgain() throws {
  let restore = try RosterRestore(newer: 2)
  var tampered = restore.rosters[2].encoded
  tampered[tampered.count - 10] ^= 0x01
  try restore.tamper(version: 3, object: tampered)
  #expect(try restore.restore()?.stopped?.version == 3)
  let database = try StateDatabase.open(
    CoordinatorDatabase.kind, in: restore.directory.path, at: restore.fleet.clock.unixSeconds)
  let store = RosterStore(database: database, trust: restore.fleet.fleetTrust, clock: restore.fleet.clock)
  var held = try #require(try store.load().held)
  #expect(held.head.rosterVersion == 2)
  for roster in restore.rosters.dropFirst(2) {
    let adoption = try store.adopt(roster.encoded, onto: held)
    #expect(adoption.adopted)
    held = try #require(adoption.held)
  }
  held = try store.adoptCheckpoint(restore.checkpoint, onto: held)
  #expect(held.checkpoint?.rosterVersion == 4)
}

@Test(.timeLimit(.minutes(1))) func aRestoreReverifiesTheSnapshotsOwnChain() throws {
  let restore = try RosterRestore()
  let elsewhere = try Fleet(keys: .fresh)
  restore.fleet.clock.advance(by: 10)
  #expect(
    throws: StorageError.restoredRosterChainRefused(
      RosterLoadError(version: 1, reason: .refused(.object(.invalidSignature))))
  ) {
    try Snapshots.restore(
      CoordinatorDatabase.kind, in: restore.directory.path, snapshot: restore.snapshot,
      at: restore.fleet.clock.unixSeconds, trust: elsewhere.fleetTrust)
  }
  // The failed restore put the current database back.
  #expect(try restore.load().held?.head.rosterVersion == 3)
  #expect(throws: StorageError.fleetTrustRequired) {
    try Snapshots.restore(
      CoordinatorDatabase.kind, in: restore.directory.path, snapshot: restore.snapshot,
      at: restore.fleet.clock.unixSeconds)
  }
}

/// A snapshot from before the roster tables would leave the node with no roster while its rosters' replay
/// records stay spent: the restore is refused and the current database stays.
@Test(.timeLimit(.minutes(1))) func aRestoreThatWouldDropTheRostersIsRefused() throws {
  let restore = try RosterRestore()
  let older = try TemporaryDirectory()
  let thirdRelease = DatabaseKind(
    name: CoordinatorDatabase.kind.name, applicationID: CoordinatorDatabase.applicationID,
    migrations: SQLiteReplayStore.migrations + CoordinatorDatabase.queueMigrations.prefix(3))
  let name = try StateDatabase.open(thirdRelease, in: older.path, at: Fleet.start).withConnection {
    try Snapshots.take(
      of: $0, kind: thirdRelease, in: restore.directory.path, label: "third-release", at: Fleet.start)
  }
  #expect(throws: StorageError.restoreWouldDropRosters) {
    try Snapshots.restore(
      CoordinatorDatabase.kind, in: restore.directory.path, snapshot: name,
      at: restore.fleet.clock.unixSeconds + 10, trust: restore.fleet.fleetTrust)
  }
  #expect(try restore.load().held?.head.rosterVersion == 3)
}

@Test(.timeLimit(.minutes(1))) func aRestoreWithNothingNewerCarriesNothing() throws {
  let restore = try RosterRestore()
  _ = try restore.restore()
  // Restoring the snapshot again: the current database now holds what the snapshot holds plus what was carried.
  let again = try restore.restore()
  #expect(again == RosterCarry(versions: [3], checkpointCarried: true, stopped: nil))
  let latest = try Snapshots.list(CoordinatorDatabase.kind, in: restore.directory.path).last
  restore.fleet.clock.advance(by: 10)
  let none = try Snapshots.restore(
    CoordinatorDatabase.kind, in: restore.directory.path, snapshot: latest,
    at: restore.fleet.clock.unixSeconds,
    trust: restore.fleet.fleetTrust)
  #expect(none.rosters == RosterCarry(versions: [], checkpointCarried: false, stopped: nil))
}

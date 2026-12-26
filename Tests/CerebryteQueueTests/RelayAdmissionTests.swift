import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// A harness holding the genesis roster and, at version 2, a roster naming a relay with the laptop marked: the
/// harness and that roster.
private func relayHarness(trust: Fleet.Trust = .development) async throws -> (Harness, VerifiedRoster) {
  let harness = try Harness(trust: trust, published: false)
  let relay = try harness.fleet.relayRoster(after: harness.fleet.roster)
  for roster in [harness.fleet.roster, relay] { _ = try await harness.queue.publishRoster(roster.encoded) }
  return (harness, relay)
}

private func rejections(_ queue: JobQueue) -> [[String: String]: Double] {
  queue.metrics.series(MetricCatalog.relayAdmissionRejectionsTotal)
}

private func published(_ reason: String) -> [String: String] { ["source": "publish", "reason": reason] }

private func kept(_ queue: JobQueue) -> Double {
  queue.metrics.series(MetricCatalog.relayAdmissionKeptTotal)[[:]] ?? 0
}

private func refused(_ reason: String, _ source: RosterSource = .publish) -> QueueAlert {
  .relayAdmissionRefused(reason: reason, source: source)
}

/// The stored row: its issue time and its exact bytes.
private func storedRow(_ harness: Harness) throws -> (issuedAt: Int64, object: Data)? {
  try harness.database.withConnection { connection in
    try connection.row("SELECT issued_at, object FROM relay_admission WHERE slot = 1") {
      (try $0.integer(0), try $0.blob(1))
    }
  }
}

/// A queue started again on `harness`'s database, with the alerts it raises.
private func restarted(_ harness: Harness) async throws -> (JobQueue, AlertLog) {
  let alerts = AlertLog()
  let queue = JobQueue(
    database: harness.database, roster: RosterHolder(fleet: harness.fleet.fleetTrust), clock: harness.clock,
    sleeper: ManualSleepClock(), metrics: .forTests(), alerts: alerts.record)
  _ = try await queue.loadRoster()
  return (queue, alerts)
}

// MARK: - Keeping

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func aRecordOfTheCurrentRosterIsKeptExactly(trust: Fleet.Trust) async throws {
  let (harness, relay) = try await relayHarness(trust: trust)
  let record = try harness.fleet.relayAdmission(of: relay)
  let publication = try await harness.queue.publishRelayAdmission(record)
  #expect(publication.kept)
  #expect(publication.relayID == Fleet.relayID)
  #expect(publication.held.record.rosterVersion == 2)
  #expect(publication.held.record.identities.map(\.id) == [Fleet.laptop])
  #expect(publication.held.expiresAt == harness.clock.unixSeconds + 3600)
  #expect(publication.held.record.acceptedUnderDevelopmentKey == (trust == .development))
  #expect(await harness.queue.heldRelayAdmission() == record)
  #expect(try storedRow(harness)?.object == record)
  #expect(kept(harness.queue) == 1)
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM development_key_acceptances WHERE object_type = 'relay-admission'")
      == (trust == .development ? 1 : 0))
  #expect(harness.alerts.all.isEmpty)
}

/// The same bytes, or a copy under a mirrored signature, change nothing and are counted as no refusal.
@Test(.timeLimit(.minutes(1))) func aRepeatOfTheHeldRecordChangesNothing() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let record = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(record)
  for again in [record, try mirrored(record)] {
    let publication = try await harness.queue.publishRelayAdmission(again)
    #expect(!publication.kept)
    #expect(publication.held.record.encoded == record)
  }
  #expect(await harness.queue.heldRelayAdmission() == record)
  #expect(kept(harness.queue) == 1)
  #expect(rejections(harness.queue).isEmpty)
  #expect(harness.alerts.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aNewerRecordReplacesTheHeldOne() async throws {
  let (harness, relay) = try await relayHarness()
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  harness.clock.advance(by: 10)
  let newer = try harness.fleet.relayAdmission(of: relay)
  #expect(try await harness.queue.publishRelayAdmission(newer).kept)
  #expect(await harness.queue.heldRelayAdmission() == newer)
  #expect(try storedRow(harness)?.issuedAt == harness.clock.unixSeconds)
  #expect(try harness.scalar("SELECT count(*) FROM relay_admission") == 1)
  #expect(kept(harness.queue) == 2)
}

/// Below the held record is stale and raises nothing: what the relay admits never moves backwards. The held pair with
/// other content is a key holder's doing, raised once by content hash.
@Test(.timeLimit(.minutes(1))) func anOlderRecordIsStaleAndAnotherAtTheHeldPairIsAConflict() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let issuedAt = harness.clock.unixSeconds
  let older = try harness.fleet.relayAdmission(of: relay, issuedAt: issuedAt - 10)
  let held = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(held)
  await expectRejection(.relayAdmission(.staleAdmission)) {
    try await harness.queue.publishRelayAdmission(older)
  }
  let conflicting = try harness.fleet.relayAdmission(of: relay, issuedAt: issuedAt, lifetime: 600)
  for _ in 0..<2 {
    await expectRejection(.relayAdmission(.admissionConflict)) {
      try await harness.queue.publishRelayAdmission(conflicting)
    }
  }
  #expect(await harness.queue.heldRelayAdmission() == held)
  #expect(
    rejections(harness.queue) == [published("stale_admission"): 1, published("admission_conflict"): 2])
  #expect(harness.alerts.all == [refused("admission_conflict")])
}

/// A list other than the roster's projection is a key holder's doing: raised. One under a key the fleet does not
/// know, naming the held pair, is refused before its signatures verify: anyone can send it, so it raises nothing.
@Test(.timeLimit(.minutes(1))) func aMismatchIsRaisedAndAForgedCopyOfTheHeldPairIsNot() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let held = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(held)
  harness.clock.advance(by: 1)
  let empty = try harness.fleet.encode(RelayAdmission.Body(identities: []))
  await expectRejection(.relayAdmission(.admissionMismatch)) {
    try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay, body: empty))
  }
  let forger = try Fleet(trust: .production, keys: .fresh)
  let forged = try forger.relayAdmission(
    of: relay, issuedAt: try SignedObject(parsing: held).header.issuedAt, lifetime: 600)
  await expectRejection(.relayAdmission(.object(.invalidSignature))) {
    try await harness.queue.publishRelayAdmission(forged)
  }
  #expect(await harness.queue.heldRelayAdmission() == held)
  #expect(harness.alerts.all == [refused("admission_mismatch")])
}

/// A record naming a roster the coordinator has not adopted yet waits for it.
@Test(.timeLimit(.minutes(1))) func aRecordOfARosterNotYetPublishedIsRosterStale() async throws {
  let (harness, relay) = try await relayHarness()
  let next = try harness.fleet.successor(of: relay) { $0.minimumEngineVersion = "0.1.3" }
  await expectRejection(.relayAdmission(.object(.rosterStale))) {
    try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: next))
  }
  #expect(await harness.queue.heldRelayAdmission() == nil)
}

@Test(.timeLimit(.minutes(1))) func aRosterWithoutARelayTakesNoRecord() async throws {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  await expectRejection(.relayAdmission(.noRelay)) {
    try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: harness.fleet.roster))
  }
  let none = try Harness(published: false)
  await expectRejection(.rosterUnavailable) {
    try await none.queue.publishRelayAdmission(try none.fleet.relayAdmission(of: none.fleet.roster))
  }
}

/// Of two newer records published at once, the later always ends held: the earlier is kept before it or refused as
/// stale after it, never kept over it.
@Test(.timeLimit(.minutes(1))) func concurrentNewerRecordsEndWithTheLaterHeld() async throws {
  let (harness, relay) = try await relayHarness()
  for round in 0..<8 {
    harness.clock.advance(by: 10)
    let now = harness.clock.unixSeconds
    let earlier = try harness.fleet.relayAdmission(of: relay, issuedAt: now - 1)
    let later = try harness.fleet.relayAdmission(of: relay, issuedAt: now)
    let outcomes = await withTaskGroup(of: (Bool, Result<Bool, QueueRejection>).self) { group in
      for (isLater, record) in [(false, earlier), (true, later)] {
        group.addTask {
          do throws(QueueRejection) {
            return (isLater, .success(try await harness.queue.publishRelayAdmission(record).kept))
          } catch {
            return (isLater, .failure(error))
          }
        }
      }
      return await group.reduce(into: [Bool: Result<Bool, QueueRejection>]()) { $0[$1.0] = $1.1 }
    }
    #expect(outcomes[true] == .success(true), "round \(round)")
    #expect(
      outcomes[false] == .success(true) || outcomes[false] == .failure(.relayAdmission(.staleAdmission)),
      "round \(round)")
    #expect(await harness.queue.heldRelayAdmission() == later, "round \(round)")
    #expect(try storedRow(harness)?.object == later, "round \(round)")
  }
  #expect(harness.alerts.all.isEmpty)
}

/// A record checked as newer than the one held, then held after a newer one was kept meanwhile, is ordered again as it
/// is recorded: refused as stale, its replay record rolled back.
@Test(.timeLimit(.minutes(1)))
func aRecordKeptMeanwhileIsOrderedAgainAsTheCheckedOneIsRecorded() async throws {
  let (harness, relay) = try await relayHarness()
  let earlier = try harness.fleet.relayAdmission(of: relay, issuedAt: Fleet.start - 1)
  let later = try harness.fleet.relayAdmission(of: relay)
  let trust = try #require(harness.roster.current)
  let checked = harness.queue.checkRelayAdmission(earlier, against: trust, held: nil)
  #expect(try await harness.queue.publishRelayAdmission(later).kept)
  await expectRejection(.relayAdmission(.staleAdmission)) {
    try await harness.queue.hold(checked, encoded: earlier, checkedAgainst: relay, admission: nil)
  }
  let header = try SignedObject(parsing: earlier).header
  #expect(
    try !harness.queue.replayStore.contains(
      ReplayKey(signer: header.signer, uniqueID: header.uniqueID), at: harness.clock.now()))
  #expect(await harness.queue.heldRelayAdmission() == later)
  #expect(rejections(harness.queue) == [published("stale_admission"): 1])
}

/// The same record published at once is kept once; the rest are repeats.
@Test(.timeLimit(.minutes(1))) func concurrentPublishesOfOneRecordKeepItOnce() async throws {
  let (harness, relay) = try await relayHarness()
  let record = try harness.fleet.relayAdmission(of: relay)
  let publications = try await withThrowingTaskGroup(of: RelayAdmissionPublication.self) { group in
    for _ in 0..<4 { group.addTask { try await harness.queue.publishRelayAdmission(record) } }
    return try await group.reduce(into: []) { $0.append($1) }
  }
  #expect(publications.filter(\.kept).count == 1)
  #expect(publications.allSatisfy { $0.held.record.encoded == record })
  #expect(kept(harness.queue) == 1)
  #expect(rejections(harness.queue).isEmpty)
}

// MARK: - Records of an older roster

/// The successor of `relay`, published a minute after it, and the time it was issued.
private func adoptingSuccessor(
  of relay: VerifiedRoster, in harness: Harness
) async throws -> (VerifiedRoster, issuedAt: Int64) {
  harness.clock.advance(by: 60)
  let next = try harness.fleet.successor(of: relay) { $0.minimumEngineVersion = "0.1.3" }
  _ = try await harness.queue.publishRoster(next.encoded)
  return (next, try SignedObject(parsing: next.encoded).header.issuedAt)
}

/// A genuine record of the roster before, signed by one of its vault nodes no later than the tolerance after the
/// next roster was, is a copy anyone holding it can send: counted, not raised. The vault signs a record with every
/// roster, so its key signs none of the old roster later than that: such a one is raised.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func aRecordOfAnOlderRosterIsRaisedUnlessItCouldBeACopy(trust: Fleet.Trust) async throws {
  let (harness, relay) = try await relayHarness(trust: trust)
  let early = try harness.fleet.relayAdmission(of: relay)
  let (_, nextIssuedAt) = try await adoptingSuccessor(of: relay, in: harness)
  let atTheTolerance = try harness.fleet.relayAdmission(of: relay, issuedAt: nextIssuedAt + 120)
  for copy in [early, atTheTolerance] {
    await expectRejection(.relayAdmission(.rosterNotCurrent)) {
      try await harness.queue.publishRelayAdmission(copy)
    }
  }
  #expect(harness.alerts.all.isEmpty)
  harness.clock.advance(by: 121)
  let fresh = try harness.fleet.relayAdmission(of: relay, issuedAt: nextIssuedAt + 121)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.publishRelayAdmission(fresh)
  }
  #expect(harness.alerts.all == [refused("roster_not_current")])
  #expect(rejections(harness.queue) == [published("roster_not_current"): 3])
}

/// A record of the roster before by an identity that was never one of its vault nodes is no copy: raised.
@Test(.timeLimit(.minutes(1))) func aRecordOfAnOlderRosterByAnIdentityNotItsVaultNodeIsRaised() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let byNode = try harness.fleet.relayAdmission(of: relay, signer: Fleet.mac)
  _ = try await adoptingSuccessor(of: relay, in: harness)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.publishRelayAdmission(byNode)
  }
  #expect(harness.alerts.all == [refused("roster_not_current")])
}

// MARK: - Roster changes and the quarantine

/// A record names the roster it lists, so adopting a newer roster drops it, from the database and from memory.
@Test(.timeLimit(.minutes(1))) func adoptingANewerRosterDropsTheRecord() async throws {
  let (harness, relay) = try await relayHarness()
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  let (next, _) = try await adoptingSuccessor(of: relay, in: harness)
  #expect(await harness.queue.heldRelayAdmission() == nil)
  #expect(try storedRow(harness) == nil)
  #expect(try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: next)).kept)
}

/// A record issued past the coordinator's time after a reset of its clock would keep a newer genuine one out: the
/// quarantine drops it.
@Test(.timeLimit(.minutes(1))) func theQuarantineDropsARecordDatedAhead() async throws {
  let (harness, relay) = try await relayHarness()
  harness.clock.advance(by: 1000)
  let issuedAt = harness.clock.unixSeconds
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  harness.clock.advance(by: -999)
  let reset = coordinatorReset(lowered: 999, appliedAt: harness.clock.unixSeconds)
  harness.latestReset.set(reset)
  let dated = try await harness.queue.quarantineDatedAhead(after: reset)
  #expect(dated.dropped.contains(DroppedAhead(objectType: .relayAdmission, issuedAt: issuedAt, nodeID: nil)))
  #expect(await harness.queue.heldRelayAdmission() == nil)
  #expect(try storedRow(harness) == nil)
  #expect(try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay)).kept)
}

@Test(.timeLimit(.minutes(1))) func theQuarantineKeepsARecordNotDatedAhead() async throws {
  let (harness, relay) = try await relayHarness()
  let record = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(record)
  try await harness.applyReset(lowered: 1)
  #expect(await harness.queue.heldRelayAdmission() == record)
}

// MARK: - Loading at start

/// The record held is verified again at start and held, expired or not, until a newer one replaces it.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func theHeldRecordIsVerifiedAgainAtStart(trust: Fleet.Trust) async throws {
  let (harness, relay) = try await relayHarness(trust: trust)
  let record = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(record)
  harness.clock.advance(by: 7200)
  let (queue, alerts) = try await restarted(harness)
  #expect(await queue.heldRelayAdmission() == record)
  #expect(alerts.all.isEmpty)
  #expect(try await queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay)).kept)
}

/// A change to the stored row, and the reason the record is then dropped for at start.
enum StoredRowChange: CaseIterable, Sendable {
  case signature, issuedAt, contentHash, expiresAt

  var sql: StaticString {
    switch self {
    case .signature:
      "UPDATE relay_admission SET object = CAST(substr(object, 1, length(object) - 1) || x'00' AS BLOB)"
    case .issuedAt: "UPDATE relay_admission SET issued_at = issued_at - 1"
    case .contentHash: "UPDATE relay_admission SET content_hash = zeroblob(32)"
    case .expiresAt: "UPDATE relay_admission SET expires_at = expires_at + 1"
    }
  }

  var reason: String { self == .signature ? "invalid_signature" : "stored_columns_disagree" }
}

/// A stored record that fails at start, whatever for, is dropped, counted and raised; the start goes on.
@Test(.timeLimit(.minutes(1)), arguments: StoredRowChange.allCases)
func aStoredRecordThatFailsAtStartIsDroppedAndRaised(change: StoredRowChange) async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  try harness.database.withConnection { try $0.execute(change.sql) }
  let (queue, alerts) = try await restarted(harness)
  #expect(await queue.heldRelayAdmission() == nil)
  #expect(try storedRow(harness) == nil)
  #expect(alerts.all == [refused(change.reason, .load)])
  #expect(rejections(queue) == [["source": "load", "reason": change.reason]: 1])
}

/// Only a restore or tampering leaves a stored record of another roster than the one loaded: dropped and raised.
@Test(.timeLimit(.minutes(1))) func aStoredRecordOfAnotherRosterIsDroppedAtStart() async throws {
  let (harness, relay) = try await relayHarness()
  let held = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay)).held
  _ = try await adoptingSuccessor(of: relay, in: harness)
  try harness.database.withConnection { try $0.keepRelayAdmission(held, at: Fleet.start) }
  let (queue, alerts) = try await restarted(harness)
  #expect(await queue.heldRelayAdmission() == nil)
  #expect(try storedRow(harness) == nil)
  #expect(alerts.all == [refused("roster_not_current", .load)])
}

// MARK: - Sweeps

/// `relay_admission_stale` is raised once each time the roster names a relay and no unexpired record is held, and
/// cleared by one; the age of the record held is set at each sweep.
@Test(.timeLimit(.minutes(1))) func aSweepRaisesStalenessOncePerCrossingAndSetsTheAge() async throws {
  let (harness, relay) = try await relayHarness()
  try await harness.sweep(after: 1)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 2, heldExpiresAt: nil)])
  #expect(harness.queue.metrics.series(MetricCatalog.relayAdmissionAgeSeconds).isEmpty)
  let expiresAt = harness.clock.unixSeconds + 600
  let tenMinutes = try harness.fleet.relayAdmission(of: relay, lifetime: 600)
  _ = try await harness.queue.publishRelayAdmission(tenMinutes)
  try await harness.sweep(after: 100)
  #expect(harness.queue.metrics.series(MetricCatalog.relayAdmissionAgeSeconds) == [[:]: 100])
  // Valid through the tolerance past its expiry, then stale.
  try await harness.sweep(after: 500 + 120)
  #expect(harness.alerts.all.count == 1)
  try await harness.sweep(after: 1)
  try await harness.sweep(after: 1)
  #expect(
    harness.alerts.all == [
      .relayAdmissionStale(rosterVersion: 2, heldExpiresAt: nil),
      .relayAdmissionStale(rosterVersion: 2, heldExpiresAt: expiresAt),
    ])
  #expect(harness.queue.metrics.series(MetricCatalog.relayAdmissionAgeSeconds) == [[:]: 722])
}

@Test(.timeLimit(.minutes(1))) func aRosterWithoutARelayIsNeverStaleForARecord() async throws {
  let harness = try Harness()
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all.isEmpty)
}

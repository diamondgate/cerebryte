import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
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

/// Every column of the stored row, in one string, to see that a change to it changed something.
private func storedColumns(_ harness: Harness) throws -> String? {
  try harness.database.withConnection { connection in
    try connection.row(
      """
      SELECT hex(object) || '|' || roster_version || '|' || issued_at || '|' || hex(content_hash) || '|' || expires_at
      FROM relay_admission WHERE slot = 1
      """
    ) { try $0.text(0) }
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

/// An admission that refuses every check of signatures as busy, as a coordinator whose verifications are all taken
/// does, and counts the checks it was asked to run.
private final class BusyAdmission: OutsideSessionAdmission {
  let asked = Mutex(0)

  func verifying<T>(
    _ operation: OperationLabel, _ check: () throws(QueueRejection) -> T
  ) throws(QueueRejection) -> T {
    asked.withLock { $0 += 1 }
    throw .verificationBusy
  }

  func charge(_ signer: AdmittedSigner) throws(QueueRejection) {}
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

/// The exact bytes held, sent again, are answered as a repeat before any check of signatures, so they take no
/// verification; a mirrored copy, other bytes, is checked and takes one. Once a roster is adopted, the bytes held
/// before are checked, and the record kept for the new roster is answered so in turn.
@Test(.timeLimit(.minutes(1))) func anExactRepeatTakesNoVerification() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let record = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(record)
  let busy = BusyAdmission()
  let publication = try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  #expect(!publication.kept && publication.held.record.encoded == record)
  #expect(publication.relayID == Fleet.relayID)
  #expect(busy.asked.withLock { $0 } == 0)
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(try mirrored(record), outsideASession: busy)
  }
  #expect(busy.asked.withLock { $0 } == 1)
  let (next, _) = try await adoptingSuccessor(of: relay, in: harness)
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  }
  #expect(busy.asked.withLock { $0 } == 2)
  let newer = try harness.fleet.relayAdmission(of: next)
  #expect(try await harness.queue.publishRelayAdmission(newer).kept)
  #expect(!(try await harness.queue.publishRelayAdmission(newer, outsideASession: busy).kept))
  #expect(busy.asked.withLock { $0 } == 2)
  #expect(kept(harness.queue) == 2)
}

/// An adoption replaces the roster off-queue readers see before it drops the record held under the roster before, so
/// for that moment a publication reads the new roster beside the old record. The exact bytes of that record, read
/// then, are checked against the new roster, not answered as a repeat of it.
@Test(.timeLimit(.minutes(1))) func theBytesHeldUnderTheRosterBeforeAreCheckedAsItIsReplaced() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let record = try harness.fleet.relayAdmission(of: relay)
  let held = try await harness.queue.publishRelayAdmission(record).held
  _ = try await adoptingSuccessor(of: relay, in: harness)
  // What a publication off the queue reads in that moment: the new roster, and the record held under the one before.
  harness.queue.heldRelayAdmissionCopy.withLock { $0 = held }
  let busy = BusyAdmission()
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  }
  #expect(busy.asked.withLock { $0 } == 1)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.publishRelayAdmission(record)
  }
}

/// Bytes held that would no longer verify as a repeat, expired past the tolerance, are checked as any record is, and
/// refused for it.
@Test(.timeLimit(.minutes(1))) func anExactRepeatOfAnExpiredRecordIsChecked() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let record = try harness.fleet.relayAdmission(of: relay, lifetime: 600)
  _ = try await harness.queue.publishRelayAdmission(record)
  harness.clock.advance(by: 600 + 120)
  #expect(!(try await harness.queue.publishRelayAdmission(record).kept))
  harness.clock.advance(by: 1)
  let busy = BusyAdmission()
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  }
  await expectRejection(.relayAdmission(.object(.expired))) {
    try await harness.queue.publishRelayAdmission(record)
  }
  #expect(busy.asked.withLock { $0 } == 1)
}

/// Bytes held, with the clock set back the tolerance since they were issued, are answered before any check, as they
/// still verify; set back a second more, they are checked, and refused as not yet valid.
@Test(.timeLimit(.minutes(1))) func anExactRepeatIssuedPastTheToleranceAheadIsChecked() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let record = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(record)
  harness.clock.advance(by: -120)
  let busy = BusyAdmission()
  #expect(!(try await harness.queue.publishRelayAdmission(record, outsideASession: busy).kept))
  #expect(busy.asked.withLock { $0 } == 0)
  harness.clock.advance(by: -1)
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  }
  await expectRejection(.relayAdmission(.object(.notYetValid))) {
    try await harness.queue.publishRelayAdmission(record)
  }
  #expect(busy.asked.withLock { $0 } == 1)
}

/// Bytes held whose signer has expired in the roster since are checked as any record is, and refused for it.
@Test(.timeLimit(.minutes(1))) func anExactRepeatAfterItsSignerExpiredIsChecked() async throws {
  let (harness, relay) = try await relayHarness(trust: .production)
  let expiring = try harness.fleet.successor(of: relay) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.vault {
      document.identities[index].expires = harness.clock.unixSeconds + 600
    }
  }
  _ = try await harness.queue.publishRoster(expiring.encoded)
  let record = try harness.fleet.relayAdmission(of: expiring)
  _ = try await harness.queue.publishRelayAdmission(record)
  harness.clock.advance(by: 600)
  #expect(!(try await harness.queue.publishRelayAdmission(record).kept))
  harness.clock.advance(by: 1)
  let busy = BusyAdmission()
  await expectRejection(.verificationBusy) {
    try await harness.queue.publishRelayAdmission(record, outsideASession: busy)
  }
  await expectRejection(.relayAdmission(.object(.signerExpired))) {
    try await harness.queue.publishRelayAdmission(record)
  }
}

/// A record checked twice as newer, then held twice, is kept by the first hold and answered as a repeat by the
/// second, which records nothing.
@Test(.timeLimit(.minutes(1))) func aCopyKeptSinceItWasCheckedIsARepeat() async throws {
  let (harness, relay) = try await relayHarness()
  let record = try harness.fleet.relayAdmission(of: relay)
  let trust = try #require(harness.roster.current)
  let first = harness.queue.checkRelayAdmission(record, against: trust, held: nil)
  let second = harness.queue.checkRelayAdmission(record, against: trust, held: nil)
  #expect(try await harness.queue.hold(first, encoded: record, checkedAgainst: relay, admission: nil).kept)
  let repeated = try await harness.queue.hold(second, encoded: record, checkedAgainst: relay, admission: nil)
  #expect(!repeated.kept && repeated.held.record.encoded == record)
  #expect(kept(harness.queue) == 1)
  #expect(rejections(harness.queue).isEmpty)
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
  let next = try harness.fleet.successor(of: relay) { $0.minimumEngineVersion = "0.0.3" }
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

/// The record held is ordered as the database holds it inside the transaction that records a newer one: a record
/// newer than the one a queue holds in memory, but older than the one stored since by another, is refused as stale,
/// and the stored one stays.
@Test(.timeLimit(.minutes(1))) func aRecordIsOrderedAgainstTheRowStored() async throws {
  let (harness, relay) = try await relayHarness()
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  let (other, _) = try await restarted(harness)
  let later = try harness.fleet.relayAdmission(of: relay, issuedAt: Fleet.start + 2)
  #expect(try await harness.queue.publishRelayAdmission(later).kept)
  await expectRejection(.relayAdmission(.staleAdmission)) {
    try await other.publishRelayAdmission(
      try harness.fleet.relayAdmission(of: relay, issuedAt: Fleet.start + 1))
  }
  #expect(try storedRow(harness)?.object == later)
}

/// A record checked against one roster and held after another was adopted is checked again against the new one:
/// refused as of a roster no longer current, and, a genuine record of the roster before, not raised.
@Test(.timeLimit(.minutes(1)))
func aRecordCheckedBeforeARosterChangeIsCheckedAgainstTheNewRoster() async throws {
  let (harness, relay) = try await relayHarness()
  let record = try harness.fleet.relayAdmission(of: relay)
  let trust = try #require(harness.roster.current)
  let checked = harness.queue.checkRelayAdmission(record, against: trust, held: nil)
  _ = try await adoptingSuccessor(of: relay, in: harness)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.hold(checked, encoded: record, checkedAgainst: relay, admission: nil)
  }
  #expect(await harness.queue.heldRelayAdmission() == nil)
  #expect(try storedRow(harness) == nil)
  #expect(harness.alerts.all.isEmpty)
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
  let next = try harness.fleet.successor(of: relay) { $0.minimumEngineVersion = "0.0.3" }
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

/// The vault signs each record at the epoch of the roster it names, so a record of the roster before at the epoch
/// of a newer one is no copy, even backdated before that roster: raised. A genuine one at the old epoch is a copy:
/// refused, and not raised.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func aRecordOfAnOlderRosterAtANewerEpochIsRaised(trust: Fleet.Trust) async throws {
  let (harness, relay) = try await relayHarness(trust: trust)
  let genuine = try harness.fleet.relayAdmission(of: relay)
  let raisedEpoch = relay.document.epoch + 1
  let forged = try harness.fleet.relayAdmission(of: relay, epoch: raisedEpoch)
  harness.clock.advance(by: 60)
  let raised = try harness.fleet.successor(of: relay) { $0.epoch = raisedEpoch }
  _ = try await harness.queue.publishRoster(raised.encoded)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.publishRelayAdmission(genuine)
  }
  #expect(harness.alerts.all.isEmpty)
  await expectRejection(.relayAdmission(.rosterNotCurrent)) {
    try await harness.queue.publishRelayAdmission(forged)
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

/// A record the quarantine dropped, sent again once it is valid, is refused as `replayed`, its replay record being
/// kept; it is no repeat of the record held since, which is another.
@Test(.timeLimit(.minutes(1))) func aCopyOfARecordTheQuarantineDroppedIsReplayed() async throws {
  let (harness, relay) = try await relayHarness()
  harness.clock.advance(by: 1000)
  let ahead = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(ahead)
  harness.clock.advance(by: -999)
  let reset = coordinatorReset(lowered: 999, appliedAt: harness.clock.unixSeconds)
  harness.latestReset.set(reset)
  _ = try await harness.queue.quarantineDatedAhead(after: reset)
  let since = try harness.fleet.relayAdmission(of: relay)
  #expect(try await harness.queue.publishRelayAdmission(since).kept)
  harness.clock.advance(by: 999)
  await expectRejection(.relayAdmission(.object(.replayed))) {
    try await harness.queue.publishRelayAdmission(ahead)
  }
  #expect(await harness.queue.heldRelayAdmission() == since)
}

/// The exact bytes of a record the quarantine dropped, with none held since, are checked, not answered as the record
/// held: refused as `replayed`.
@Test(.timeLimit(.minutes(1))) func theExactBytesOfARecordTheQuarantineDroppedAreChecked() async throws {
  let (harness, relay) = try await relayHarness()
  harness.clock.advance(by: 1000)
  let ahead = try harness.fleet.relayAdmission(of: relay)
  _ = try await harness.queue.publishRelayAdmission(ahead)
  harness.clock.advance(by: -999)
  let reset = coordinatorReset(lowered: 999, appliedAt: harness.clock.unixSeconds)
  harness.latestReset.set(reset)
  _ = try await harness.queue.quarantineDatedAhead(after: reset)
  harness.clock.advance(by: 999)
  await expectRejection(.relayAdmission(.object(.replayed))) {
    try await harness.queue.publishRelayAdmission(ahead)
  }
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
  case signature, rosterVersion, issuedAt, contentHash, expiresAt

  var sql: StaticString {
    switch self {
    // The last byte is swapped for another, never set to a fixed value it may already have.
    case .signature:
      """
      UPDATE relay_admission SET object = CAST(substr(object, 1, length(object) - 1)
        || CASE WHEN substr(object, -1) = x'00' THEN x'01' ELSE x'00' END AS BLOB)
      """
    case .rosterVersion: "UPDATE relay_admission SET roster_version = roster_version + 1"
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
  let before = try storedColumns(harness)
  try harness.database.withConnection { try $0.execute(change.sql) }
  #expect(try storedColumns(harness) != before)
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
  try await harness.sweep(after: 121)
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

/// For the clock tolerance after a roster is adopted, the record the vault signs with it is not yet stale; after
/// it, it is. A roster loaded at start waits for nothing.
@Test(.timeLimit(.minutes(1))) func noRecordIsStaleForTheToleranceAfterARosterIsAdopted() async throws {
  let (harness, relay) = try await relayHarness()
  _ = try await harness.queue.publishRelayAdmission(try harness.fleet.relayAdmission(of: relay))
  _ = try await adoptingSuccessor(of: relay, in: harness)
  try await harness.sweep(after: 120)
  #expect(harness.alerts.all.isEmpty)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 3, heldExpiresAt: nil)])
  let (queue, alerts) = try await restarted(harness)
  try await queue.sweep()
  #expect(alerts.all == [.relayAdmissionStale(rosterVersion: 3, heldExpiresAt: nil)])
}

/// The wait is dated from the first roster adopted since a record was last held: rosters adopted after it, with no
/// record, put the alert off no further, and the alert raised stays raised for a roster adopted after it.
@Test(.timeLimit(.minutes(1))) func rosterAfterRosterWithoutARecordPutsTheAlertOffNoFurther() async throws {
  let (harness, relay) = try await relayHarness()
  harness.clock.advance(by: 100)
  let next = try harness.fleet.successor(of: relay) { $0.minimumEngineVersion = "0.0.3" }
  _ = try await harness.queue.publishRoster(next.encoded)
  try await harness.sweep(after: 20)
  #expect(harness.alerts.all.isEmpty)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 3, heldExpiresAt: nil)])
  let after = try harness.fleet.successor(of: next) { $0.minimumEngineVersion = "0.0.4" }
  _ = try await harness.queue.publishRoster(after.encoded)
  try await harness.sweep(after: 121)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 3, heldExpiresAt: nil)])
}

/// A clock set back during the wait restarts it from the time the clock shows now, so the wait is never over before
/// it began: the alert is raised only once the clock tolerance has passed again.
@Test(.timeLimit(.minutes(1))) func aClockSetBackDuringTheWaitRestartsIt() async throws {
  let (harness, _) = try await relayHarness()
  try await harness.sweep(after: 60)
  try await harness.sweep(after: -100)
  #expect(harness.alerts.all.isEmpty)
  try await harness.sweep(after: 120)
  #expect(harness.alerts.all.isEmpty)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 2, heldExpiresAt: nil)])
}

/// A roster naming no relay awaits no record: the wait runs from the first roster adopted that names one.
@Test(.timeLimit(.minutes(1))) func theWaitRunsFromTheFirstRosterNamingARelay() async throws {
  let harness = try Harness(published: false)
  _ = try await harness.queue.publishRoster(harness.fleet.roster.encoded)
  harness.clock.advance(by: 200)
  let relay = try harness.fleet.relayRoster(after: harness.fleet.roster)
  _ = try await harness.queue.publishRoster(relay.encoded)
  try await harness.sweep(after: 120)
  #expect(harness.alerts.all.isEmpty)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all == [.relayAdmissionStale(rosterVersion: 2, heldExpiresAt: nil)])
}

@Test(.timeLimit(.minutes(1))) func aRosterWithoutARelayIsNeverStaleForARecord() async throws {
  let harness = try Harness()
  try await harness.sweep(after: 1)
  #expect(harness.alerts.all.isEmpty)
}

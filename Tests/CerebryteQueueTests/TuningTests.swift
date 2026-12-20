import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Tuning the queue with a signed `scheduling-tuning` (docs/spec/job-queue.md, "Tunable values"): within the
// roster's bounds, from an operator device with a touch, chained to the tuning it replaces.

extension Harness {
  /// Gives the roster scheduling bounds.
  func bound(_ bounds: SchedulingBounds? = Fleet.schedulingBounds) throws {
    try changeRoster { $0.scheduling = bounds }
  }

  @discardableResult
  func tune(
    previous: Data? = nil, _ change: (inout SchedulingSettings) -> Void = { _ in }
  ) async throws -> SchedulingState {
    try await queue.tune(try fleet.tuning(settings(change), previous: previous))
  }

  /// The policy events, oldest first: reason, setting, old and new value.
  func policyEvents() throws -> [[String?]] {
    try database.withConnection { connection in
      try connection.rows(
        "SELECT reason, setting, old_value, new_value FROM scheduling_policy_events ORDER BY sequence"
      ) { row in [try row.text(0), try row.optionalText(1), try row.optionalText(2), try row.optionalText(3)]
      }
    }
  }
}

extension Harness {
  /// The queue on the same database and roster, as a coordinator restarted with other defaults.
  func restarted(withDefaults change: (inout QueuePolicy.Tuning) -> Void) throws -> JobQueue {
    var tuning = QueuePolicy.Tuning()
    change(&tuning)
    return JobQueue(
      database: database, roster: roster, clock: clock, sleeper: ManualSleepClock(),
      policy: try QueuePolicy(tuning), alerts: alerts.record)
  }

  /// The bounds the last policy event recorded, as stored.
  func lastRecordedBounds() throws -> String? {
    try database.withConnection { connection in
      try connection.row("SELECT bounds FROM scheduling_policy_events ORDER BY sequence DESC LIMIT 1") {
        try $0.optionalText(0)
      } ?? nil
    }
  }
}

func settings(_ change: (inout SchedulingSettings) -> Void) -> SchedulingSettings {
  var settings = SchedulingSettings()
  change(&settings)
  return settings
}

private func grant(_ permission: String, _ condition: GrantCondition = .none) -> Grant {
  Grant(permission: permission, scope: GrantScope(), condition: condition)
}

// MARK: - Applying a tuning

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningWithinTheBoundsAppliesToTheNextDecision() async throws {
  let harness = try Harness()
  try harness.bound()
  let object = try harness.fleet.tuning(settings { $0.offerTimeoutSeconds = 90 })
  let state = try await harness.queue.tune(object)
  #expect(state.effective.offerTimeout == 90)
  #expect(state.effective.queuedLimit == 20)
  #expect(state.rosterVersion == 2)
  #expect(state.bounds == Fleet.schedulingBounds)
  let applied = try #require(state.tuning)
  #expect(applied.object == object)
  #expect(applied.contentHash == (try SignedObject(parsing: object)).contentHash)
  #expect(applied.signer == Fleet.laptop)
  #expect(applied.appliedAt == Fleet.start)
  #expect(harness.queue.policy.offerTimeout == 90)
  _ = try await harness.submit()
  let offer = try await harness.offer()
  #expect(offer.offerExpiresAt == Fleet.start + 90)
  #expect(try harness.policyEvents() == [["baseline", nil, nil, nil], ["tuning_applied", nil, nil, nil]])
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 1)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningReplacesTheWholeTuningAndAbsentSettingsTakeTheirDefaults()
  async throws
{
  let harness = try Harness()
  try harness.bound()
  let first = try await harness.tune {
    $0.offerTimeoutSeconds = 90
    $0.queuedLimit = 40
  }
  let second = try await harness.tune(previous: first.tuning?.contentHash) { $0.queuedLimit = 50 }
  #expect(second.effective.offerTimeout == 60)
  #expect(second.effective.queuedLimit == 50)
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSettingWithoutBoundsIsNotTunableAndTheObjectIsNotSpent() async throws {
  let harness = try Harness()
  let object = try harness.fleet.tuning(settings { $0.offerTimeoutSeconds = 90 })
  await expectRejection(.settingNotTunable("offer_timeout_seconds")) { try await harness.queue.tune(object) }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 0)
  // Once the roster bounds it, the same object is taken.
  try harness.bound()
  #expect(try await harness.queue.tune(object).effective.offerTimeout == 90)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func valuesOutsideTheBoundsOrTheSafetyRangeAreRefusedNotClamped() async throws
{
  let harness = try Harness()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 1, max: 300)))
  await expectRejection(.tuningOutOfBounds("offer_timeout_seconds")) {
    try await harness.tune { $0.offerTimeoutSeconds = 301 }
  }
  // Inside the bounds, below the safety range.
  await expectRejection(.tuningOutOfBounds("offer_timeout_seconds")) {
    try await harness.tune { $0.offerTimeoutSeconds = 9 }
  }
  try harness.bound()
  let lostBeforeSuspect = QueueRejection.invalidTuning(
    "node_lost_after_seconds must be greater than node_suspect_after_seconds")
  await expectRejection(lostBeforeSuspect) { try await harness.tune { $0.nodeSuspectAfterSeconds = 200 } }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 0)
  #expect(harness.queue.policy == QueuePolicy())
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func malformedTuningBodiesAreRefused() async throws {
  let harness = try Harness()
  try harness.bound()
  func object(_ body: String) throws -> Data {
    try harness.fleet.sign(
      .schedulingTuning, body: Data(body.utf8), by: Fleet.laptop, lifetime: 300,
      presenceKey: harness.fleet.laptopPresenceKey)
  }
  await expectRejection(.body(.unknownField)) {
    try await harness.queue.tune(try object(#"{"settings":{"offer_timeout":90}}"#))
  }
  await expectRejection(.body(.nonIntegerNumber)) {
    try await harness.queue.tune(try object(#"{"settings":{"offer_timeout_seconds":90.5}}"#))
  }
  await expectRejection(.body(.malformedBody)) {
    try await harness.queue.tune(try object(#"{"settings":{"offer_timeout_seconds":"90"}}"#))
  }
  await expectRejection(.invalidBody("previous_hash must be a 32-byte content hash")) {
    try await harness.queue.tune(try object(#"{"previous_hash":"AAAA","settings":{}}"#))
  }
}

// MARK: - Who may tune

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningNeedsThePresenceOfItsSigner() async throws {
  let harness = try Harness()
  try harness.bound()
  // The laptop's grant has the condition none: the permission's floor still needs a touch.
  await expectRejection(.permissionDenied(.presenceRequired)) {
    try await harness.queue.tune(try harness.fleet.tuning(touched: false))
  }
  await expectRejection(.object(.invalidSignature)) {
    try await harness.queue.tune(try harness.fleet.tuning(presenceKey: harness.fleet.consolePresenceKey))
  }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 0)
}

/// The signed-object layer refuses a presence signature by any identity but the signer.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPresenceSignatureByAnotherIdentityIsRefused() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .schedulingTuning,
    fleetID: Fleet.fleetID, uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: Fleet.start,
    expiresAt: Fleet.start + 300, epoch: 1, rosterVersion: 1, signer: .rosterKey(Fleet.laptop),
    presenceSigner: .rosterKey(Fleet.console), audience: "coordinator")
  let object = try SignedObject.sign(
    header: header,
    body: fleet.encode(SchedulingTuningBody(previousHash: nil, settings: SchedulingSettings())),
    signers: [
      .identity(.rosterKey(Fleet.laptop), fleet.key(Fleet.laptop)),
      .presence(.rosterKey(Fleet.console), fleet.consolePresenceKey),
    ]
  ).encoded
  await expectRejection(.object(.presenceSignerMismatch)) { try await harness.queue.tune(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningNeedsTheTuningGrant() async throws {
  let harness = try Harness()
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("policy.read")]) }
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.tune(try harness.fleet.tuning())
  }
  try harness.changeRoster { $0.bind(Fleet.laptop, toRoleWith: [grant("schedule.tuning.write", .console)]) }
  await expectRejection(.permissionDenied(.consoleRequired)) {
    try await harness.queue.tune(try harness.fleet.tuning())
  }
  try harness.changeRoster {
    $0.update(Fleet.laptop) { $0.presenceKey?.protection = KeyProtection(mldsa: .software, ecdsa: .software) }
  }
  await expectRejection(.permissionDenied(.presenceKeyNotHardware)) {
    try await harness.queue.tune(try harness.fleet.tuning())
  }
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded, arguments: [Fleet.agent, Fleet.phone, Fleet.mac, Fleet.console])
func onlyAnOperatorDeviceMayTune(signer: String) async throws {
  let harness = try Harness()
  try harness.bound()
  await expectRejection(.wrongIdentityKind) {
    try await harness.queue.tune(try harness.fleet.tuning(by: signer, touched: false))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningObjectIsCheckedLikeAnyOther() async throws {
  let harness = try Harness()
  let fleet = harness.fleet
  let body = try fleet.encode(SchedulingTuningBody(previousHash: nil, settings: SchedulingSettings()))
  func object(lifetime: Int64 = 300, issuedAt: Int64? = nil, audience: String? = nil) throws -> Data {
    try fleet.sign(
      .schedulingTuning, body: body, by: Fleet.laptop, issuedAt: issuedAt, lifetime: lifetime,
      audience: audience,
      presenceKey: fleet.laptopPresenceKey)
  }
  await expectRejection(.object(.lifetimeTooLong)) { try await harness.queue.tune(try object(lifetime: 301)) }
  await expectRejection(.object(.wrongAudience)) {
    try await harness.queue.tune(try object(audience: "workers"))
  }
  await expectRejection(.object(.expired)) {
    try await harness.queue.tune(try object(issuedAt: Fleet.start - 1_000))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningAcceptedUnderTheDevelopmentRosterIsLogged() async throws {
  let harness = try Harness()
  try await harness.tune()
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM development_key_acceptances WHERE object_type = 'scheduling-tuning'") == 1)
}

// MARK: - The chain

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anIdenticalRepeatOfTheCurrentTuningIsAnsweredAndAnyOtherRepeatIsReplayed()
  async throws
{
  let harness = try Harness()
  try harness.bound()
  let first = try harness.fleet.tuning(settings { $0.queuedLimit = 40 })
  let applied = try await harness.queue.tune(first)
  #expect(try await harness.queue.tune(first) == applied)
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 1)
  let second = try harness.fleet.tuning(
    settings { $0.queuedLimit = 50 }, previous: applied.tuning?.contentHash)
  _ = try await harness.queue.tune(second)
  // The older object, after a newer one: never a rollback.
  await expectRejection(.object(.replayed)) { try await harness.queue.tune(first) }
  #expect(harness.queue.policy.queuedLimit == 50)
}

/// Copies sent at once all pass the signed-object checks before any is recorded: every one is the current tuning
/// by the time it is decided, so each is answered as a repeat, never refused as a broken chain.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func copiesOfATuningSentAtOnceAreAllAnswered() async throws {
  let harness = try Harness()
  try harness.bound()
  var previous: Data?
  for round in 0..<20 {
    let object = try harness.fleet.tuning(settings { $0.queuedLimit = Int64(21 + round) }, previous: previous)
    let states = try await withThrowingTaskGroup(of: SchedulingState.self) { group in
      for _ in 0..<4 { group.addTask { try await harness.queue.tune(object) } }
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(states.count == 4)
    #expect(Set(states.map(\.tuning?.contentHash)).count == 1)
    previous = states.first?.tuning?.contentHash
  }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 20)
}

/// A repeat is authorized again: the signer must still hold the grant when it sends the same bytes.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRepeatOfTheCurrentTuningIsRefusedOnceTheGrantIsRevoked() async throws {
  let harness = try Harness()
  try harness.bound()
  let object = try harness.fleet.tuning(settings { $0.queuedLimit = 40 })
  _ = try await harness.queue.tune(object)
  try harness.changeRoster { document in
    document.scheduling = Fleet.schedulingBounds
    document.bind(Fleet.laptop, toRoleWith: [grant("policy.read")])
  }
  await expectRejection(.permissionDenied(.permissionNotGranted)) { try await harness.queue.tune(object) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningMustNameTheTuningItReplaces() async throws {
  let harness = try Harness()
  try harness.bound()
  await expectRejection(.tuningChainBroken) {
    try await harness.tune(previous: Data(repeating: 1, count: 32)) { $0.queuedLimit = 40 }
  }
  let first = try await harness.tune { $0.queuedLimit = 40 }
  let parent = try #require(first.tuning?.contentHash)
  // A new first tuning, and two tunings of the same parent: only the first of those two is taken.
  await expectRejection(.tuningChainBroken) { try await harness.tune { $0.queuedLimit = 45 } }
  _ = try await harness.tune(previous: parent) { $0.queuedLimit = 50 }
  await expectRejection(.tuningChainBroken) {
    try await harness.tune(previous: parent) { $0.queuedLimit = 60 }
  }
  #expect(harness.queue.policy.queuedLimit == 50)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDatabaseRefusesATuningThatDoesNotReplaceTheCurrentOne() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.tune { $0.queuedLimit = 40 }
  #expect(throws: (any Error).self) {
    try harness.database.withConnection {
      try $0.run(
        """
        INSERT INTO scheduling_tunings (sequence, content_hash, previous_hash, signer, unique_id, roster_version,
          object, applied_at)
        VALUES (2, ?1, NULL, 'laptop', ?2, 1, x'00', 1)
        """, [.blob(Data(repeating: 2, count: 32)), .blob(Data(count: 16))])
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theTuningLogsAreAppendOnly() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.tune { $0.queuedLimit = 40 }
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE scheduling_tunings SET applied_at = 0") },
    { try $0.run("DELETE FROM scheduling_tunings") },
    { try $0.run("UPDATE scheduling_policy_events SET at = 0") },
    { try $0.run("DELETE FROM scheduling_policy_events") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aPolicyEventNamesASettingExactlyWhenItMovedOne() throws {
  let harness = try Harness()
  func insert(_ reason: String, setting: String?) throws {
    try harness.database.withConnection { connection in
      try connection.run(
        """
        INSERT INTO scheduling_policy_events
          (at, reason, roster_version, tuning_hash, setting, old_value, new_value, effective)
        VALUES (1, ?1, 1, NULL, ?2, ?2, ?2, '{}')
        """, [.text(reason), setting.map { .text($0) } ?? .null])
    }
  }
  #expect(throws: (any Error).self) { try insert("baseline", setting: "queued_limit") }
  #expect(throws: (any Error).self) { try insert("bounds_recorded", setting: "queued_limit") }
  #expect(throws: (any Error).self) { try insert("bounds_widened", setting: nil) }
  #expect(throws: (any Error).self) { try insert("engine_default_changed", setting: nil) }
  #expect(throws: (any Error).self) { try insert("bounds_moved", setting: "queued_limit") }
  try insert("baseline", setting: nil)
  try insert("bounds_recorded", setting: nil)
  try insert("bounds_widened", setting: "queued_limit")
  try insert("engine_default_changed", setting: "queued_limit")
}

/// The grant is checked under the roster the object was verified against and the bounds are the current
/// roster's, so a roster landing between the two refuses the tuning, unspent, to be sent again.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTuningCheckedUnderAnOlderRosterIsRefusedToBeSentAgain() async throws {
  let harness = try Harness()
  try harness.bound()
  let object = try harness.fleet.tuning(settings { $0.offerTimeoutSeconds = 90 })
  let gate = RequestGate(
    roster: harness.roster, clock: harness.clock, replayStore: SQLiteReplayStore(database: harness.database))
  let request = try gate.check(
    object, as: .schedulingTuning, from: [.operatorDevice], body: SchedulingTuningBody.self)
  var narrower = Fleet.schedulingBounds
  narrower.offerTimeoutSeconds = TuningBound(min: 30, max: 45)
  try harness.landNextRoster { $0.scheduling = narrower }
  await expectRejection(.rosterChanged(checked: 2, current: 3)) { try await harness.queue.tune(request) }
  #expect(try harness.scalar("SELECT count(*) FROM scheduling_tunings") == 0)
  #expect(harness.queue.rosterChangedRefusals == [.schedulingTuning: 1])
  // Sent again, it is checked under the current roster, whose bounds refuse it.
  await expectRejection(.tuningOutOfBounds("offer_timeout_seconds")) { try await harness.queue.tune(object) }
  try harness.bound()
  #expect(try await harness.queue.tune(object).effective.offerTimeout == 90)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theTuningOutlivesARestartOfTheCoordinator() async throws {
  let harness = try Harness()
  try harness.bound()
  let applied = try await harness.tune { $0.offerTimeoutSeconds = 90 }
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.clock, sleeper: ManualSleepClock())
  #expect(try await restarted.schedulingState(for: Fleet.laptop) == applied)
  #expect(restarted.policy.offerTimeout == 90)
  // Nothing moved, so nothing more is logged.
  #expect(try harness.policyEvents().count == 2)
}

// MARK: - The roster changes under the tuning

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterThatNarrowsTheBoundsClampsTheTunedValueAndLogsIt() async throws {
  let harness = try Harness()
  try harness.bound()
  let applied = try await harness.tune {
    $0.offerTimeoutSeconds = 90
    $0.queuedLimit = 40
  }
  var narrower = Fleet.schedulingBounds
  narrower.offerTimeoutSeconds = TuningBound(min: 30, max: 45)
  try harness.bound(narrower)
  try await harness.queue.sweep()
  #expect(harness.queue.policy.offerTimeout == 45)
  #expect(harness.queue.policy.queuedLimit == 40)
  #expect(
    try harness.policyEvents() == [
      ["baseline", nil, nil, nil], ["tuning_applied", nil, nil, nil],
      ["bounds_clamped", "offer_timeout_seconds", "90", "45"],
    ])
  #expect(
    harness.alerts.all == [
      .schedulingSettingChanged(
        reason: .boundsClamped, setting: "offer_timeout_seconds", from: "90", to: "45", rosterVersion: 2)
    ])
  // The stored tuning stays the chain head.
  let state = try await harness.queue.schedulingState(for: Fleet.laptop)
  #expect(state.tuning == applied.tuning)
  // Widened again, the tuned value is back.
  try harness.bound()
  _ = try await harness.submit()
  #expect(harness.queue.policy.offerTimeout == 90)
  #expect(try harness.policyEvents().last == ["bounds_widened", "offer_timeout_seconds", "45", "90"])
  #expect(
    harness.alerts.all.last
      == .schedulingSettingChanged(
        reason: .boundsWidened, setting: "offer_timeout_seconds", from: "45", to: "90", rosterVersion: 2))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterThatRemovesABoundPinsTheSettingToItsDefault() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.tune {
    $0.offerTimeoutSeconds = 90
    $0.retryBackoffSeconds = [10]
  }
  var fewer = Fleet.schedulingBounds
  fewer.offerTimeoutSeconds = nil
  fewer.retryBackoffSeconds = nil
  try harness.bound(fewer)
  try await harness.queue.sweep()
  #expect(harness.queue.policy.offerTimeout == 60)
  #expect(harness.queue.policy.retryBackoff == [30, 120])
  #expect(
    try harness.policyEvents().suffix(2) == [
      ["tuning_pinned_by_roster", "offer_timeout_seconds", "90", "60"],
      ["tuning_pinned_by_roster", "retry_backoff_seconds", "[10]", "[30,120]"],
    ])
}

/// Fewer retry steps allowed is a clamp and more a widening, even when the steps that remain are unchanged.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aChangeInTheRetryStepsAllowedIsLoggedByItsDirection() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.tune { $0.retryBackoffSeconds = [10, 20, 30] }
  var fewer = Fleet.schedulingBounds
  fewer.retryBackoffSeconds = BackoffBound(min: 10, max: 3_600, maxSteps: 1)
  try harness.bound(fewer)
  try await harness.queue.sweep()
  #expect(
    try harness.policyEvents().last == ["bounds_clamped", "retry_backoff_seconds", "[10,20,30]", "[10]"])
  try harness.bound()
  try await harness.queue.sweep()
  #expect(
    try harness.policyEvents().last == ["bounds_widened", "retry_backoff_seconds", "[10]", "[10,20,30]"])
}

/// A bound that moves the value from one side of the tuned value to the other, no nearer to it, still holds
/// it away from it: `bounds_clamped`.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoundMovingTheValueNoNearerTheTunedValueIsLoggedAsClamped() async throws
{
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.tune { $0.offerTimeoutSeconds = 50 }
  var below = Fleet.schedulingBounds
  below.offerTimeoutSeconds = TuningBound(min: 30, max: 40)
  try harness.bound(below)
  try await harness.queue.sweep()
  var above = Fleet.schedulingBounds
  above.offerTimeoutSeconds = TuningBound(min: 60, max: 70)
  try harness.bound(above)
  try await harness.queue.sweep()
  #expect(
    try harness.policyEvents().suffix(2) == [
      ["bounds_clamped", "offer_timeout_seconds", "50", "40"],
      ["bounds_clamped", "offer_timeout_seconds", "40", "60"],
    ])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterLeavingNoValidLivenessPairFallsBackToTheEngineDefaultsWithAnAlert()
  async throws
{
  let harness = try Harness()
  try harness.bound(SchedulingBounds(nodeLostAfterSeconds: TuningBound(min: 30, max: 50)))
  try await harness.queue.sweep()
  #expect(harness.queue.policy.nodeLostAfter == 180)
  #expect(harness.alerts.all == [.livenessThresholdsAtEngineDefaults(rosterVersion: 2)])
  #expect(try harness.policyEvents() == [["baseline", nil, nil, nil]])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterBoundingBothLivenessThresholdsGetsAValidPairWithinThem()
  async throws
{
  let harness = try Harness()
  try harness.bound(
    SchedulingBounds(
      nodeSuspectAfterSeconds: TuningBound(min: 30, max: 100),
      nodeLostAfterSeconds: TuningBound(min: 50, max: 60)))
  try await harness.queue.sweep()
  #expect(harness.queue.policy.nodeSuspectAfter == 59)
  #expect(harness.queue.policy.nodeLostAfter == 60)
  #expect(!harness.alerts.all.contains(.livenessThresholdsAtEngineDefaults(rosterVersion: 2)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDefaultOutsideNewBoundsIsClampedIntoThemAndLogged() async throws {
  let harness = try Harness()
  try await harness.queue.sweep()
  try harness.bound(SchedulingBounds(queuedLimit: TuningBound(min: 40, max: 50)))
  _ = try await harness.submit()
  #expect(harness.queue.policy.queuedLimit == 40)
  #expect(
    try harness.policyEvents() == [
      ["baseline", nil, nil, nil], ["bounds_clamped", "queued_limit", "20", "40"],
    ])
}

// MARK: - What moved a setting

/// The first time the coordinator computes the policy on a database, there is nothing to compare it with: it
/// records the values in force and the bounds as a baseline, and raises nothing.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theFirstPolicyOnADatabaseIsRecordedAsABaseline() async throws {
  let harness = try Harness()
  try harness.bound(SchedulingBounds(queuedLimit: TuningBound(min: 40, max: 50)))
  try await harness.queue.sweep()
  #expect(harness.queue.policy.queuedLimit == 40)
  #expect(try harness.policyEvents() == [["baseline", nil, nil, nil]])
  #expect(harness.alerts.all.isEmpty)
  let recorded = try harness.database.withConnection { connection in
    try connection.rows("SELECT effective, bounds FROM scheduling_policy_events") { row in
      [try row.text(0), try row.optionalText(1)]
    }
  }
  #expect(recorded.count == 1)
  #expect(recorded.first?.first??.contains(#""queued_limit":40"#) == true)
  #expect(recorded.first?.last == #"{"queued_limit":{"max":50,"min":40}}"#)
}

/// A new engine with other defaults, under the same roster, logs each setting the defaults moved, bounded or
/// not, as `engine_default_changed`.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSettingMovedByANewEngineDefaultIsLoggedAsSuch() async throws {
  let harness = try Harness()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300)))
  try await harness.queue.sweep()
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 70
  tuning.liveAttemptLimit = 3
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.clock, sleeper: ManualSleepClock(),
    policy: try QueuePolicy(tuning), alerts: harness.alerts.record)
  try await restarted.sweep()
  #expect(
    try harness.policyEvents() == [
      ["baseline", nil, nil, nil], ["engine_default_changed", "offer_timeout_seconds", "60", "70"],
      ["engine_default_changed", "live_attempt_limit", "2", "3"],
    ])
  #expect(
    harness.alerts.all.first
      == .schedulingSettingChanged(
        reason: .engineDefaultChanged, setting: "offer_timeout_seconds", from: "60", to: "70",
        rosterVersion: 2))
}

/// A setting that a new default and a narrower bound move together is logged as clamped: the bound is why it
/// is not at the new default.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNewDefaultClampedByANarrowerBoundIsLoggedAsClamped() async throws {
  let harness = try Harness()
  try harness.bound()
  try await harness.queue.sweep()
  var narrower = Fleet.schedulingBounds
  narrower.offerTimeoutSeconds = TuningBound(min: 30, max: 65)
  try harness.bound(narrower)
  var tuning = QueuePolicy.Tuning()
  tuning.offerTimeout = 70
  let restarted = JobQueue(
    database: harness.database, roster: harness.roster, clock: harness.clock, sleeper: ManualSleepClock(),
    policy: try QueuePolicy(tuning), alerts: harness.alerts.record)
  try await restarted.sweep()
  #expect(restarted.policy.offerTimeout == 65)
  #expect(try harness.policyEvents().last == ["bounds_clamped", "offer_timeout_seconds", "60", "65"])
}

/// A roster that changes the bounds without moving any value still records them, so a later default change is
/// told apart from the bounds by the bounds actually in force.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterThatMovesNothingStillRecordsItsBounds() async throws {
  let harness = try Harness()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 60)))
  try await harness.queue.sweep()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300)))
  try await harness.queue.sweep()
  #expect(try harness.policyEvents() == [["baseline", nil, nil, nil], ["bounds_recorded", nil, nil, nil]])
  #expect(harness.alerts.all.isEmpty)
  try await harness.restarted { $0.offerTimeout = 70 }.sweep()
  #expect(try harness.policyEvents().last == ["engine_default_changed", "offer_timeout_seconds", "60", "70"])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aRosterThatDropsABoundWithoutMovingItsValueRecordsTheBounds() async throws
{
  let harness = try Harness()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 60)))
  try await harness.queue.sweep()
  try harness.bound(SchedulingBounds(queuedLimit: TuningBound(min: 1, max: 100)))
  try await harness.queue.sweep()
  #expect(try harness.policyEvents().last == ["bounds_recorded", nil, nil, nil])
  try await harness.restarted { $0.offerTimeout = 70 }.sweep()
  #expect(try harness.policyEvents().last == ["engine_default_changed", "offer_timeout_seconds", "60", "70"])
}

/// Only the roster in force at a refresh counts; one replaced before any refresh saw it leaves no trace, and a
/// roster with the same bounds as the last event records nothing.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func severalRostersBetweenTwoRefreshesRecordOnlyTheLastBounds() async throws {
  let harness = try Harness()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300)))
  try await harness.queue.sweep()
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 40)))
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 200)))
  try await harness.queue.sweep()
  #expect(try harness.policyEvents() == [["baseline", nil, nil, nil], ["bounds_recorded", nil, nil, nil]])
  #expect(try harness.lastRecordedBounds() == #"{"offer_timeout_seconds":{"max":200,"min":30}}"#)
  try harness.bound(SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 200)))
  try await harness.queue.sweep()
  #expect(try harness.policyEvents().count == 2)
}

/// A bound removed while the default changes: a tuned value was held by the bound, so the roster is the cause;
/// an untuned one is at the new default either way, so the default is.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoundRemovedAlongsideADefaultChangeIsLoggedByWhatHeldTheValue()
  async throws
{
  var withoutOffer = Fleet.schedulingBounds
  withoutOffer.offerTimeoutSeconds = nil
  let tuned = try Harness()
  try tuned.bound()
  _ = try await tuned.tune { $0.offerTimeoutSeconds = 90 }
  try tuned.bound(withoutOffer)
  try await tuned.restarted { $0.offerTimeout = 70 }.sweep()
  #expect(try tuned.policyEvents().last == ["tuning_pinned_by_roster", "offer_timeout_seconds", "90", "70"])
  let untuned = try Harness()
  try untuned.bound()
  try await untuned.queue.sweep()
  try untuned.bound(withoutOffer)
  try await untuned.restarted { $0.offerTimeout = 70 }.sweep()
  #expect(try untuned.policyEvents().last == ["engine_default_changed", "offer_timeout_seconds", "60", "70"])
}

// MARK: - When a change takes effect

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLowerClaimWaitAppliesToTheNextClaimAndHeartbeatsCarryIt() async throws {
  let harness = try Harness()
  try harness.bound()
  #expect(try await harness.queue.heartbeat(try harness.fleet.heartbeat()).maximumClaimWait == 25)
  try await harness.tune { $0.maximumClaimWaitSeconds = 10 }
  await expectRejection(.invalidBody("wait_seconds must be 0 to 10")) {
    try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 11))
  }
  #expect(try await harness.queue.heartbeat(try harness.fleet.heartbeat()).maximumClaimWait == 10)
}

/// A heartbeat recomputes the policy itself, so its reply carries a limit a new roster has just pinned.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHeartbeatCarriesTheClaimWaitOfTheRosterItArrivesUnder() async throws {
  let harness = try Harness()
  #expect(try await harness.queue.heartbeat(try harness.fleet.heartbeat()).maximumClaimWait == 25)
  try harness.bound(SchedulingBounds(maximumClaimWaitSeconds: TuningBound(min: 5, max: 5)))
  #expect(try await harness.queue.heartbeat(try harness.fleet.heartbeat()).maximumClaimWait == 5)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aClaimIsCheckedAgainstTheLimitOfTheRosterItArrivesUnder() async throws {
  let harness = try Harness()
  try await harness.heartbeat()
  // The roster pins the claim wait at 5 before any request has seen it.
  try harness.bound(SchedulingBounds(maximumClaimWaitSeconds: TuningBound(min: 5, max: 5)))
  await expectRejection(.invalidBody("wait_seconds must be 0 to 5")) {
    try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 6))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aShorterRuntimeGraceTakesBackAnAttemptAtTheNextSweep() async throws {
  let harness = try Harness()
  try harness.bound()
  let offer = try await harness.running()
  // Past the job's 600 s and a 60 s grace, but not the default 300 s; the node is still heartbeating.
  harness.clock.advance(by: 600 + 61)
  try await harness.heartbeat(running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)])
  try await harness.queue.sweep()
  #expect(try await harness.job(offer.jobID).state == .running)
  try await harness.tune { $0.runtimeGraceSeconds = 60 }
  try await harness.queue.sweep()
  #expect(try await harness.job(offer.jobID).attempts.last?.endReason == .runtimeExceeded)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aHigherLimitWakesAWaitingClaim() async throws {
  let harness = try Harness()
  try harness.bound()
  _ = try await harness.running(by: Fleet.agent)
  _ = try await harness.running(by: Fleet.agent)
  _ = try await harness.submit(by: Fleet.agent)
  try await harness.heartbeat(Fleet.otherMac)
  let claim = Task {
    try await harness.queue.claim(try harness.fleet.claim(by: Fleet.otherMac, waitSeconds: 20))
  }
  try await eventually { await harness.queue.waitingClaims == 1 }
  try await harness.tune { $0.liveAttemptLimit = 3 }
  guard case .offer = try await value(of: claim) else {
    Issue.record("the waiting claim was not offered the job")
    return
  }
}

// MARK: - Reading the policy

@Test(.timeLimit(.minutes(1)), .diagRecorded) func readingThePolicyNeedsThePolicyReadGrant() async throws {
  let harness = try Harness()
  try harness.bound()
  let state = try await harness.queue.schedulingState(for: Fleet.laptop)
  #expect(state.tuning == nil)
  #expect(state.effective == QueuePolicy())
  #expect(state.bounds == Fleet.schedulingBounds)
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.schedulingState(for: Fleet.agent)
  }
  let empty = try Harness(roster: RosterHolder(fleet: try Fleet().fleetTrust))
  await expectRejection(.rosterUnavailable) { try await empty.queue.schedulingState(for: Fleet.laptop) }
}

/// The grant, the bounds and the values in force all come from one roster: read under a roster no longer held,
/// the policy is refused, and nothing is computed or logged for the roster held. Only the queue replaces the
/// roster, so a read through the API never sees this; the refusal is counted with no object type.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func thePolicyIsReadUnderOneRoster() async throws {
  let harness = try Harness()
  try harness.bound()
  let read = try #require(harness.roster.current?.roster)
  _ = try await harness.queue.schedulingState(for: Fleet.laptop)
  let events = try harness.policyEvents()
  var narrower = Fleet.schedulingBounds
  narrower.offerTimeoutSeconds = TuningBound(min: 30, max: 45)
  try harness.landNextRoster { document in
    document.scheduling = narrower
    document.bind(Fleet.laptop, toRoleWith: [grant("schedule.tuning.write")])
  }
  await expectRejection(.rosterChanged(checked: 2, current: 3)) {
    try await harness.queue.schedulingState(for: Fleet.laptop, under: read)
  }
  #expect(try harness.policyEvents() == events)
  #expect(harness.queue.rosterChangedRefusals == [nil: 1])
  await expectRejection(.permissionDenied(.permissionNotGranted)) {
    try await harness.queue.schedulingState(for: Fleet.laptop)
  }
}

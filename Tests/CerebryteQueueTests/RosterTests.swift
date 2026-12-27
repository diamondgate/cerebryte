import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// A refusal's labels as `roster_rejections_total` and `roster_checkpoint_rejections_total` carry them, with
/// the kind of object added.
private func rejected(_ objectType: String, _ reason: String) -> [String: String] {
  ["object_type": objectType, "source": "publish", "reason": reason]
}

private func rosterRejections(_ queue: JobQueue) -> [[String: String]: Double] {
  var all: [[String: String]: Double] = [:]
  let families = [
    (MetricCatalog.rosterRejectionsTotal, "roster"),
    (MetricCatalog.rosterCheckpointRejectionsTotal, "roster-checkpoint"),
  ]
  for (family, objectType) in families {
    for (labels, count) in queue.metrics.series(family) {
      all[labels.merging(["object_type": objectType]) { $1 }] = count
    }
  }
  return all
}

/// The harness's fleet chain from version 1, each roster after the first with `change` applied in turn.
private func chain(
  _ harness: Harness, _ count: Int, _ change: (Int, inout RosterDocument) -> Void = { _, _ in }
) throws -> [VerifiedRoster] {
  var rosters = [harness.fleet.roster]
  while rosters.count < count {
    let version = rosters.count + 1
    rosters.append(
      try harness.fleet.successor(of: rosters[rosters.count - 1]) { document in
        document.minimumEngineVersion = "0.0.\(version)"
        change(version, &document)
      })
  }
  return rosters
}

/// Publishes `rosters` in order to a harness that held none, expecting each to be adopted.
@discardableResult
private func publish(_ rosters: [VerifiedRoster], to harness: Harness) async throws -> RosterState? {
  var state: RosterState?
  for roster in rosters {
    let publication = try await harness.queue.publishRoster(roster.encoded)
    #expect(publication.adopted?.contentHash == roster.contentHash)
    state = publication.state
  }
  return state
}

private func suspending(_ id: String, after roster: VerifiedRoster, in harness: Harness) throws
  -> VerifiedRoster
{
  try harness.fleet.successor(of: roster) { document in
    for index in document.identities.indices where document.identities[index].id == id {
      document.identities[index].status = .suspended
    }
  }
}

// MARK: - Loading at start

@Test(.timeLimit(.minutes(1))) func aCheckpointThatFailsAtLoadIsNotHeldAndIsRaised() async throws {
  let harness = try Harness(published: false)
  let store = RosterStore(database: harness.database, trust: harness.fleet.fleetTrust, clock: harness.clock)
  let held = try #require(store.adopt(sequence: [harness.fleet.roster.encoded], onto: nil).held)
  _ = try store.adoptCheckpoint(try harness.fleet.checkpoint(of: held.head), onto: held)
  try harness.database.withConnection { connection in
    var object = try #require(try connection.row("SELECT object FROM roster_checkpoint") { try $0.blob(0) })
    object[object.count - 1] ^= 0x01
    try connection.run("UPDATE roster_checkpoint SET object = ?1", [.blob(object)])
  }
  let loaded = try await harness.queue.loadRoster()
  #expect(loaded.held?.head.rosterVersion == 1)
  #expect(loaded.held?.checkpoint == nil)
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "invalid_signature", source: .load)])
  #expect(harness.roster.current?.roster.contentHash == harness.fleet.roster.contentHash)
}

/// A stored roster that loads but cannot be applied is reported with the cause, not as an unreadable store.
@Test(.timeLimit(.minutes(1))) func aRosterThatCannotBeAppliedAtStartIsReportedWithItsCause() async throws {
  let harness = try Harness(published: false)
  let store = RosterStore(database: harness.database, trust: harness.fleet.fleetTrust, clock: harness.clock)
  _ = store.adopt(sequence: [harness.fleet.roster.encoded], onto: nil)
  try harness.database.withConnection { connection in
    try connection.execute(
      """
      CREATE TEMP TRIGGER fail_policy BEFORE INSERT ON scheduling_policy_events
      BEGIN SELECT RAISE(ABORT, 'injected'); END
      """)
  }
  await #expect(throws: RosterStartError.apply(version: 1, .storeUnavailable)) {
    try await harness.queue.loadRoster()
  }
}

/// A job accepted under a roster newer than the one loaded (its rows truncated) is left for that roster to
/// judge, as placement would, though its submitter is suspended in the roster loaded.
@Test(.timeLimit(.minutes(1))) func theStartLeavesAJobAcceptedUnderANewerRoster() async throws {
  let harness = try Harness(published: false)
  let first = harness.fleet.roster
  let suspended = try suspending(Fleet.laptop, after: first, in: harness)
  let reinstated = try harness.fleet.successor(of: suspended) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].status = .active
    }
  }
  try await publish([first, suspended, reinstated], to: harness)
  let job = try await harness.submit()
  try harness.database.withConnection { connection in
    try connection.execute("DROP TRIGGER rosters_no_delete")
    try connection.run("DELETE FROM rosters WHERE version = 3")
  }
  let loaded = try await harness.queue.loadRoster()
  #expect(loaded.held?.head.rosterVersion == 2)
  // Read directly: the suspended submitter may not read it under the roster loaded.
  let state = try harness.database.withConnection { connection in
    try connection.row("SELECT state FROM jobs WHERE lower(hex(job_id)) = ?1", [.text(job.jobID)]) {
      try $0.text(0)
    }
  }
  #expect(state == "queued")
}

// MARK: - Publishing rosters

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.Trust.development, .production])
func theFirstRosterIsAcceptedAgainstTheFleetTrust(trust: Fleet.Trust) async throws {
  let harness = try Harness(trust: trust, published: false)
  await expectRejection(.rosterUnavailable) { try await harness.queue.submit(try harness.fleet.jobSpec()) }
  let state = try await publish([harness.fleet.roster], to: harness)
  #expect(
    state
      == RosterState(
        version: 1, contentHash: harness.fleet.roster.contentHash, epoch: 1,
        development: trust == .development,
        checkpointIssuedAt: nil))
  #expect(harness.roster.current?.roster.contentHash == harness.fleet.roster.contentHash)
  _ = try await harness.submit()
  #expect(try harness.scalar("SELECT count(*) FROM rosters") == 1)
  // Development objects are logged with the roster; production ones are not.
  #expect(
    try harness.scalar("SELECT count(*) FROM development_key_acceptances WHERE object_type = 'roster'")
      == (trust == .development ? 1 : 0))
}

/// The development-key acceptance log names the development key as `development_key` and an identity by its id. No
/// roster gives an identity that id, so no row of an identity's can be read as, or collide with, one of the
/// development key's (issue #197).
@Test(.timeLimit(.minutes(1))) func noIdentityCanTakeTheDevelopmentKeysAcceptanceSigner() async throws {
  #expect(RosterIdentity.reservedIDs.contains(JobQueue.developmentKeySigner))
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  var document = harness.fleet.roster.document
  document.version = 2
  document.previousHash = harness.fleet.roster.contentHash
  var impostor = document.identities[0]
  impostor.id = JobQueue.developmentKeySigner
  impostor.identityKey.publicKey = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  impostor.presenceKey = nil
  document.identities.append(impostor)
  let issued = harness.fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster, fleetID: Fleet.fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 600, epoch: 1,
    rosterVersion: 1, signer: .developmentKey, audience: RosterVerifier.audience)
  let encoded = try SignedObject.sign(
    header: header, body: try harness.fleet.encode(document),
    signers: [.identity(.developmentKey, harness.fleet.developmentKey)]
  ).encoded
  await expectRejection(.roster(.reservedName)) { try await harness.queue.publishRoster(encoded) }
  #expect(
    harness.alerts.all == [.rosterRefused(reason: "reserved_name", source: .publish, claimedVersion: 2)])
  #expect(rosterRejections(harness.queue) == [rejected("roster", "reserved_name"): 1])
  #expect(harness.roster.current?.roster.rosterVersion == 1)
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM development_key_acceptances WHERE signer = ?1",
      [.text(JobQueue.developmentKeySigner)]) == 1)
  #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") == 1)
}

@Test(.timeLimit(.minutes(1))) func aSuccessorIsAdoptedAndTheSameBytesAreARepeat() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let again = try await harness.queue.publishRoster(rosters[1].encoded)
  #expect(again.adopted == nil)
  #expect(again.state.version == 2)
  await expectRejection(.roster(.object(.replayed))) {
    try await harness.queue.publishRoster(try mirrored(rosters[1].encoded))
  }
  #expect(try harness.scalar("SELECT count(*) FROM rosters") == 2)
}

@Test(.timeLimit(.minutes(1))) func concurrentPublishesOfOneRosterAdoptItOnce() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish([rosters[0]], to: harness)
  let publications = try await withThrowingTaskGroup(of: RosterPublication.self) { group in
    for _ in 0..<4 { group.addTask { try await harness.queue.publishRoster(rosters[1].encoded) } }
    return try await group.reduce(into: []) { $0.append($1) }
  }
  #expect(publications.filter { $0.adopted != nil }.count == 1)
  #expect(publications.allSatisfy { $0.state.version == 2 })
}

@Test(.timeLimit(.minutes(1))) func concurrentPublishesOfOneCheckpointKeepItOnce() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 1)
  try await publish(rosters, to: harness)
  let checkpoint = try harness.fleet.checkpoint(of: rosters[0])
  let states = try await withThrowingTaskGroup(of: RosterState.self) { group in
    for _ in 0..<4 { group.addTask { try await harness.queue.publishCheckpoint(checkpoint) } }
    return try await group.reduce(into: []) { $0.append($1) }
  }
  let issuedAt = try SignedObject(parsing: checkpoint).header.issuedAt
  #expect(states.allSatisfy { $0.checkpointIssuedAt == issuedAt })
  #expect(rosterRejections(harness.queue).isEmpty)
  #expect(harness.alerts.all.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aGapIsRefusedAndRaised() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 3)
  try await publish([rosters[0]], to: harness)
  // Ahead of the coordinator: published out of order, not a roster the coordinator should fetch.
  await expectRejection(.rosterOutOfOrder(basedOn: 2, current: 1)) {
    try await harness.queue.publishRoster(rosters[2].encoded)
  }
  #expect(
    harness.alerts.all == [
      .rosterRefused(reason: "not_based_on_current_roster", source: .publish, claimedVersion: 3)
    ])
  #expect(harness.roster.current?.roster.rosterVersion == 1)
}

@Test(.timeLimit(.minutes(1))) func aForkIsRefusedAndRaised() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let built = try harness.fleet.successor(of: other) { $0.minimumEngineVersion = "0.0.91" }
  await expectRejection(.roster(.chainBroken)) { try await harness.queue.publishRoster(built.encoded) }
  #expect(
    harness.alerts.all == [
      .rosterRefused(reason: "chain_broken", source: .publish, claimedVersion: 3),
      .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex),
    ])
  // The other version 2 itself does not replace version 2, and is a fork too.
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(other.encoded)
  }
  #expect(
    harness.alerts.all.suffix(2) == [
      .rosterRefused(reason: "not_based_on_current_roster", source: .publish, claimedVersion: 2),
      .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex),
    ])
}

/// A roster refused for its minimum engine version, and where it puts itself: on another version 2 (`forked`) or the held one.
struct NewerRoster: CustomTestStringConvertible, Sendable {
  let testDescription: String
  var version: UInt64 = 3
  var forked = true
  var epoch: UInt64 = 1
  var headerEpoch: UInt64 = 1
  var minimum = "999.0.0"
  var fleetID = Fleet.fleetID
  /// Whether it shows a fork: of the previous hash it names, or of its own content when its version is held.
  let fork: Bool
}

/// The minimum is reported before the chain is checked, so a high one must not hide a fork.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    NewerRoster(testDescription: "after another version 2", fork: true),
    NewerRoster(testDescription: "another version 2", version: 2, fork: true),
    NewerRoster(testDescription: "the next version", forked: false, fork: false),
    NewerRoster(testDescription: "a version skipped ahead", version: 9, forked: false, fork: false),
    NewerRoster(testDescription: "an epoch its header does not have", epoch: 2, fork: false),
    NewerRoster(testDescription: "a fleet its header does not name", fleetID: UUID(), fork: false),
    NewerRoster(testDescription: "a version no roster may have", version: 1 << 53, fork: false),
    NewerRoster(
      testDescription: "an epoch no roster may have", epoch: 1 << 53, headerEpoch: 1 << 53, fork: false),
    NewerRoster(testDescription: "a minimum that is no version", minimum: "1.0", fork: true),
  ])
func aForkThatNeedsANewerEngineIsStillRaised(newer: NewerRoster) async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  var document = rosters[1].document
  document.version = newer.version
  document.previousHash =
    newer.version == 2 ? rosters[0].contentHash : (newer.forked ? other : rosters[1]).contentHash
  document.epoch = newer.epoch
  document.fleetID = newer.fleetID
  document.minimumEngineVersion = newer.minimum
  // Signed here for a header epoch the fleet's signing helpers do not take.
  let issued = harness.fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster, fleetID: Fleet.fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 60,
    epoch: newer.headerEpoch, rosterVersion: 2, signer: .developmentKey, presenceSigner: nil,
    audience: RosterVerifier.audience)
  let encoded = try SignedObject.sign(
    header: header, body: try harness.fleet.encode(document),
    signers: [.identity(.developmentKey, harness.fleet.developmentKey)]
  ).encoded
  let rejection =
    newer.minimum == "999.0.0"
    ? RosterRejection.engineTooOld(minimum: newer.minimum, engine: SemanticVersion.engine.description)
    : .invalidEngineVersion
  await expectRejection(.roster(rejection)) { try await harness.queue.publishRoster(encoded) }
  let published = newer.version == 2 ? try SignedObject(parsing: encoded).contentHash : other.contentHash
  let raised = QueueAlert.rosterForkDetected(
    version: 2, held: rosters[1].contentHash.lowercaseHex, published: published.lowercaseHex)
  #expect(
    harness.alerts.all
      == [.rosterRefused(reason: rejection.reason, source: .publish, claimedVersion: newer.version)]
      + (newer.fork ? [raised] : []))
}

/// A minimum is raised for what older engines cannot read, so a fork is found in a roster that carries some: a
/// member this engine does not know, or a value its model cannot decode.
@Test(.timeLimit(.minutes(1)), arguments: ["future_rule", "tiers"])
func aForkThisEngineCannotReadIsStillRaised(member: String) async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  var document = rosters[1].document
  document.version = 3
  document.previousHash = other.contentHash
  document.minimumEngineVersion = "999.0.0"
  var json = try #require(
    try JSONSerialization.jsonObject(with: try harness.fleet.encode(document)) as? [String: Any])
  json[member] = 1
  let encoded = try harness.fleet.signByDevelopmentKey(
    .roster, body: try JSONSerialization.data(withJSONObject: json), audience: RosterVerifier.audience,
    rosterVersion: 2)
  await expectRejection(
    .roster(.engineTooOld(minimum: "999.0.0", engine: SemanticVersion.engine.description))
  ) { try await harness.queue.publishRoster(encoded) }
  #expect(
    harness.alerts.all == [
      // The alert's own reading of the version is the whole model's, which `tiers` defeats.
      .rosterRefused(reason: "engine_too_old", source: .publish, claimedVersion: member == "tiers" ? nil : 3),
      .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex),
    ])
}

/// The same for a roster refused before its signers are checked, which the vault node and a console signed.
@Test(.timeLimit(.minutes(1))) func anOlderForkThisEngineCannotDecodeIsStillRaised() async throws {
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  var json = try #require(
    try JSONSerialization.jsonObject(with: try harness.fleet.encode(rosters[1].document)) as? [String: Any])
  json["tiers"] = 1
  let issued = harness.fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster, fleetID: Fleet.fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + 60, epoch: 1,
    rosterVersion: 1, signer: .rosterKey(Fleet.vault), presenceSigner: .rosterKey(Fleet.console),
    audience: RosterVerifier.audience)
  let encoded = try SignedObject.sign(
    header: header, body: try JSONSerialization.data(withJSONObject: json),
    signers: [
      .identity(.rosterKey(Fleet.vault), harness.fleet.key(Fleet.vault)),
      .presence(.rosterKey(Fleet.console), harness.fleet.consolePresenceKey),
    ]
  ).encoded
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(encoded)
  }
  #expect(
    harness.alerts.all.last
      == .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex,
        published: try SignedObject(parsing: encoded).contentHash.lowercaseHex))
}

/// An older roster at a held version is a fork only when the vault node and a console signed it; any other
/// identity of the roster can sign such an object, and is only refused.
@Test(.timeLimit(.minutes(1))) func anOlderRosterAtAHeldVersionIsAForkOnlyFromTheRosterSigners() async throws
{
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(other.encoded)
  }
  #expect(
    harness.alerts.all.last
      == .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex))
  let byAgent = try harness.fleet.sign(
    .roster, body: try SignedObject(parsing: other.encoded).body, by: Fleet.agent, lifetime: 3600,
    audience: RosterVerifier.audience)
  let before = harness.alerts.all.count
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(byAgent)
  }
  #expect(
    !harness.alerts.all.dropFirst(before).contains {
      if case .rosterForkDetected = $0 { true } else { false }
    })
}

/// A vault-signed checkpoint naming another roster at the version held: two rosters share it.
@Test(.timeLimit(.minutes(1))) func aCheckpointOfAnotherRosterAtTheHeldVersionIsAFork() async throws {
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  await expectRejection(.checkpoint(.rosterMismatch)) {
    try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: other))
  }
  #expect(
    harness.alerts.all.suffix(2) == [
      .rosterCheckpointRefused(reason: "roster_mismatch", source: .publish),
      .rosterForkDetected(
        version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex),
    ])
}

@Test(.timeLimit(.minutes(1))) func rostersFromTheWrongSignersOrTrustAreRefused() async throws {
  let harness = try Harness(trust: .production, published: false)
  await expectRejection(.roster(.object(.developmentSignerNotAccepted))) {
    try await harness.queue.publishRoster(try Fleet(keys: .fresh).roster.encoded)
  }
  try await publish([harness.fleet.roster], to: harness)
  let next = try chain(harness, 2)[1]
  // The same document under a worker node's signature alone.
  let byNode = try harness.fleet.sign(
    .roster, body: harness.fleet.encode(next.document), by: Fleet.mac, lifetime: 3600,
    audience: RosterVerifier.audience)
  await expectRejection(.roster(.signersNotAuthorized)) { try await harness.queue.publishRoster(byNode) }
  let misaddressed = try harness.fleet.sign(
    .roster, body: harness.fleet.encode(next.document), by: Fleet.mac, lifetime: 3600, audience: Fleet.mac)
  await expectRejection(.roster(.object(.wrongAudience))) {
    try await harness.queue.publishRoster(misaddressed)
  }
  #expect(harness.roster.current?.roster.rosterVersion == 1)
}

/// Anyone who can reach the API can send objects whose signatures fail: those are counted, not raised.
@Test(.timeLimit(.minutes(1))) func refusalsBeforeTheSignaturesVerifyRaiseNoAlert() async throws {
  let harness = try Harness(trust: .production, published: false)
  try await publish([harness.fleet.roster], to: harness)
  let next = try chain(harness, 2)[1]
  let stranger = try SoftwareCompositeSigningKey()
  let junk: [(Data, QueueRejection)] = [
    (Data("junk".utf8), .roster(.object(.malformed))),
    (try Fleet(keys: .fresh).roster.encoded, .roster(.object(.developmentSignerNotAccepted))),
    (try Fleet(trust: .production, keys: .fresh).roster.encoded, .roster(.object(.invalidSignature))),
    (
      // An unknown signer naming a newer roster: refused before any signature is checked.
      try harness.fleet.sign(
        .roster, body: harness.fleet.encode(next.document), by: "stranger", lifetime: 3600,
        audience: RosterVerifier.audience, rosterVersion: 5, signingKey: stranger),
      .roster(.notBasedOnCurrentRoster)
    ),
  ]
  let checkpointJunk: [(Data, QueueRejection)] = [
    (Data("junk".utf8), .checkpoint(.object(.malformed))),
    (
      try Fleet(trust: .production, keys: .fresh).checkpoint(of: harness.fleet.roster),
      .checkpoint(.object(.invalidSignature))
    ),
  ]
  for round in 0..<100 {
    let (object, rejection) = junk[round % junk.count]
    await expectRejection(rejection) { try await harness.queue.publishRoster(object) }
    let (checkpoint, refusal) = checkpointJunk[round % checkpointJunk.count]
    await expectRejection(refusal) { try await harness.queue.publishCheckpoint(checkpoint) }
  }
  #expect(harness.alerts.all.isEmpty)
  let counts = rosterRejections(harness.queue)
  #expect(counts.filter { $0.key["object_type"] == "roster" }.values.reduce(0, +) == 100)
  #expect(counts.filter { $0.key["object_type"] == "roster-checkpoint" }.values.reduce(0, +) == 100)
  #expect(counts[rejected("roster", "malformed")] == 25)
  #expect(counts.keys.allSatisfy { $0["source"] == "publish" })
}

/// Anyone holding a genuine roster or checkpoint can send a copy (a mirrored ECDSA signature makes new bytes),
/// or an old checkpoint once expired: refused after the signatures verified, but counted, not raised.
@Test(.timeLimit(.minutes(1))) func copiesOfGenuineObjectsRaiseNoAlert() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let checkpoint = try harness.fleet.checkpoint(of: harness.fleet.roster)
  _ = try await harness.queue.publishCheckpoint(checkpoint)
  await expectRejection(.roster(.object(.replayed))) {
    try await harness.queue.publishRoster(try mirrored(harness.fleet.roster.encoded))
  }
  await expectRejection(.checkpoint(.object(.replayed))) {
    try await harness.queue.publishCheckpoint(try mirrored(checkpoint))
  }
  let old = try harness.fleet.checkpoint(of: harness.fleet.roster, issuedAt: Fleet.start - 1000)
  await expectRejection(.checkpoint(.object(.expired))) { try await harness.queue.publishCheckpoint(old) }
  // After a new epoch, copies from before it are refused as stale before any replay or expiry check.
  let next = try harness.fleet.successor(of: harness.fleet.roster) { $0.epoch = 2 }
  try await publish([next], to: harness)
  await expectRejection(.roster(.object(.staleEpoch))) {
    try await harness.queue.publishRoster(try mirrored(harness.fleet.roster.encoded))
  }
  await expectRejection(.checkpoint(.object(.staleEpoch))) {
    try await harness.queue.publishCheckpoint(try mirrored(checkpoint))
  }
  // Once its replay record has lapsed, a copy is refused for its place in the chain.
  harness.clock.advance(by: 3600 + 120 + 1)
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(try mirrored(next.encoded))
  }
  #expect(harness.alerts.all.isEmpty)
  #expect(
    rosterRejections(harness.queue) == [
      rejected("roster", "replayed"): 1,
      rejected("roster-checkpoint", "replayed"): 1,
      rejected("roster-checkpoint", "expired"): 1,
      rejected("roster", "stale_epoch"): 1,
      rejected("roster-checkpoint", "stale_epoch"): 1,
      rejected("roster", "not_based_on_current_roster"): 1,
    ])
}

/// A key holder who reuses a genuine object's unique id is refused as a replay, but the object is no copy:
/// raised, and checked for a fork.
@Test(.timeLimit(.minutes(1))) func aReusedUniqueIDHidesNoFork() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let checkpoint = try harness.fleet.checkpoint(of: rosters[1])
  _ = try await harness.queue.publishCheckpoint(checkpoint)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let forged = try signedByDevelopmentKey(
    .roster, body: try SignedObject(parsing: other.encoded).body,
    reusing: rosters[1].encoded, rosterVersion: 1, in: harness)
  await expectRejection(.roster(.object(.replayed))) { try await harness.queue.publishRoster(forged) }
  let held = rosters[1].contentHash.lowercaseHex
  #expect(
    harness.alerts.all == [
      .rosterRefused(reason: "replayed", source: .publish, claimedVersion: 2),
      .rosterForkDetected(
        version: 2, held: held, published: try SignedObject(parsing: forged).contentHash.lowercaseHex),
    ])
  let forgedCheckpoint = try signedByDevelopmentKey(
    .rosterCheckpoint, body: try harness.fleet.encode(CheckpointBody(rosterHash: other.contentHash)),
    reusing: checkpoint, rosterVersion: 2, in: harness)
  await expectRejection(.checkpoint(.object(.replayed))) {
    try await harness.queue.publishCheckpoint(forgedCheckpoint)
  }
  #expect(
    harness.alerts.all.suffix(2) == [
      .rosterCheckpointRefused(reason: "replayed", source: .publish),
      .rosterForkDetected(version: 2, held: held, published: other.contentHash.lowercaseHex),
    ])
}

/// A checkpoint naming a stored roster at its version and epoch is still no copy when a copy could not be
/// refused that way, a vault node of that roster did not sign it, or it was issued after the next roster:
/// each of these is a key holder's doing, and raised.
@Test(.timeLimit(.minutes(1))) func keyHolderMisuseOfACheckpointIsRaised() async throws {
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2) { version, document in
    // Lets the vault node's key expire while version 2 is current.
    guard version == 2 else { return }
    for index in document.identities.indices where document.identities[index].id == Fleet.vault {
      document.identities[index].expires = Fleet.start + 1000
    }
  }
  try await publish(rosters, to: harness)
  let names = { (roster: VerifiedRoster) in
    try harness.fleet.encode(CheckpointBody(rosterHash: roster.contentHash))
  }
  func byVault(
    _ roster: VerifiedRoster, issuedAt: Int64? = nil, lifetime: Int64 = 300,
    audience: String = RosterVerifier.audience,
    fleetID: UUID = Fleet.fleetID
  ) throws -> Data {
    try harness.fleet.sign(
      .rosterCheckpoint, body: try names(roster), by: Fleet.vault, issuedAt: issuedAt, lifetime: lifetime,
      audience: audience, fleetID: fleetID, rosterVersion: roster.rosterVersion)
  }
  harness.clock.advance(by: 200)
  let cases: [(Data, RosterCheckpointRejection)] = [
    (
      try harness.fleet.sign(
        .rosterCheckpoint, body: try names(rosters[1]), by: Fleet.mac, lifetime: 300,
        audience: RosterVerifier.audience, rosterVersion: 2),
      .signersNotAuthorized
    ),
    (try byVault(rosters[1], issuedAt: harness.fleet.clock.unixSeconds + 86_400), .object(.notYetValid)),
    (try byVault(rosters[1], lifetime: 86_400), .object(.lifetimeTooLong)),
    (try byVault(rosters[0]), .rosterNotCurrent),
    (try byVault(rosters[1], audience: Fleet.mac), .object(.wrongAudience)),
    (try byVault(rosters[1], fleetID: UUID()), .object(.wrongFleet)),
    (
      // The test fleet's vault node has no presence key; the laptop has both.
      try harness.fleet.sign(
        .rosterCheckpoint, body: try names(rosters[1]), by: Fleet.laptop, lifetime: 300,
        audience: RosterVerifier.audience, rosterVersion: 2, presenceKey: harness.fleet.laptopPresenceKey),
      .signersNotAuthorized
    ),
  ]
  for (checkpoint, rejection) in cases {
    await expectRejection(.checkpoint(rejection)) { try await harness.queue.publishCheckpoint(checkpoint) }
    #expect(
      harness.alerts.all.last == .rosterCheckpointRefused(reason: rejection.reason, source: .publish),
      "\(rejection)")
  }
  harness.clock.advance(by: 1000)
  await expectRejection(.checkpoint(.object(.signerExpired))) {
    try await harness.queue.publishCheckpoint(try byVault(rosters[1]))
  }
  #expect(harness.alerts.all.last == .rosterCheckpointRefused(reason: "signer_expired", source: .publish))
  #expect(harness.alerts.all.count == cases.count + 1)
}

/// A genuine checkpoint of an older roster, issued before the next roster was, is a copy anyone holding it can
/// send, here one the coordinator never saw: counted, not raised.
@Test(.timeLimit(.minutes(1))) func aGenuineCheckpointOfAnOlderRosterIsACopy() async throws {
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2)
  let old = try harness.fleet.checkpoint(of: rosters[0])
  try await publish(rosters, to: harness)
  harness.clock.advance(by: 100)
  await expectRejection(.checkpoint(.rosterNotCurrent)) { try await harness.queue.publishCheckpoint(old) }
  #expect(harness.alerts.all.isEmpty)
  #expect(
    rosterRejections(harness.queue) == [
      rejected("roster-checkpoint", "roster_not_current"): 1
    ])
}

/// Under development trust only the development key signs rosters: a vault node and console of the roster
/// raise no fork.
@Test(.timeLimit(.minutes(1))) func underDevelopmentTrustAVaultNodeShowsNoFork() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let now = harness.fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: .roster, fleetID: Fleet.fleetID,
    uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: now, expiresAt: now + 3600, epoch: 1,
    rosterVersion: 1,
    signer: .rosterKey(Fleet.vault), presenceSigner: .rosterKey(Fleet.console),
    audience: RosterVerifier.audience)
  let byVault = try SignedObject.sign(
    header: header, body: try SignedObject(parsing: other.encoded).body,
    signers: [
      .identity(.rosterKey(Fleet.vault), harness.fleet.key(Fleet.vault)),
      .presence(.rosterKey(Fleet.console), harness.fleet.consolePresenceKey),
    ]
  ).encoded
  await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
    try await harness.queue.publishRoster(byVault)
  }
  #expect(
    harness.alerts.all == [
      .rosterRefused(reason: "not_based_on_current_roster", source: .publish, claimedVersion: 2)
    ])
}

/// A checkpoint naming the held roster under another epoch is no copy of a genuine one: raised.
@Test(.timeLimit(.minutes(1))) func aCheckpointUnderAnotherEpochIsNoCopy() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let checkpoint = try signedByDevelopmentKey(
    .rosterCheckpoint,
    body: try harness.fleet.encode(CheckpointBody(rosterHash: harness.fleet.roster.contentHash)),
    reusing: try harness.fleet.checkpoint(of: harness.fleet.roster), rosterVersion: 1, epoch: 2, in: harness)
  await expectRejection(.checkpoint(.rosterMismatch)) {
    try await harness.queue.publishCheckpoint(checkpoint)
  }
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "roster_mismatch", source: .publish)])
}

/// Only a vault node's checkpoint can show a fork: any identity of the roster can reuse a unique id of its own.
@Test(.timeLimit(.minutes(1))) func aReplayedCheckpointByAnotherIdentityIsNoFork() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let heartbeat = try harness.fleet.heartbeat(rosterVersion: 2)
  _ = try await harness.queue.heartbeat(heartbeat)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let byNode = try harness.fleet.sign(
    .rosterCheckpoint, body: try harness.fleet.encode(CheckpointBody(rosterHash: other.contentHash)),
    by: Fleet.mac, lifetime: 300, audience: RosterVerifier.audience,
    uniqueID: try SignedObject(parsing: heartbeat).header.uniqueID, rosterVersion: 2)
  await expectRejection(.checkpoint(.object(.replayed))) { try await harness.queue.publishCheckpoint(byNode) }
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "replayed", source: .publish)])
}

/// Only a vault node of the roster a checkpoint names signs genuine ones: another node's checkpoint of the held
/// roster, reusing the unique id of its own heartbeat, is no copy and is raised.
@Test(.timeLimit(.minutes(1))) func aReplayedCheckpointByANodeOutsideTheVaultIsRaised() async throws {
  let harness = try Harness(trust: .production, published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let heartbeat = try harness.fleet.heartbeat(rosterVersion: 2)
  _ = try await harness.queue.heartbeat(heartbeat)
  let byNode = try harness.fleet.sign(
    .rosterCheckpoint, body: try harness.fleet.encode(CheckpointBody(rosterHash: rosters[1].contentHash)),
    by: Fleet.mac, lifetime: 300, audience: RosterVerifier.audience,
    uniqueID: try SignedObject(parsing: heartbeat).header.uniqueID, rosterVersion: 2)
  await expectRejection(.checkpoint(.object(.replayed))) { try await harness.queue.publishCheckpoint(byNode) }
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "replayed", source: .publish)])
}

/// Under development trust a vault node signs no checkpoint: reusing the unique id of its own heartbeat, it
/// raises no fork.
@Test(.timeLimit(.minutes(1))) func underDevelopmentTrustAVaultNodeCheckpointShowsNoFork() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let heartbeat = try harness.fleet.heartbeat(by: Fleet.vault, rosterVersion: 2)
  _ = try await harness.queue.heartbeat(heartbeat)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  let byVault = try harness.fleet.sign(
    .rosterCheckpoint, body: try harness.fleet.encode(CheckpointBody(rosterHash: other.contentHash)),
    by: Fleet.vault, lifetime: 300, audience: RosterVerifier.audience,
    uniqueID: try SignedObject(parsing: heartbeat).header.uniqueID, rosterVersion: 1)
  await expectRejection(.checkpoint(.object(.replayed))) {
    try await harness.queue.publishCheckpoint(byVault)
  }
  #expect(harness.alerts.all == [.rosterCheckpointRefused(reason: "replayed", source: .publish)])
}

/// An object signed by the development key with the unique id of `original`.
private func signedByDevelopmentKey(
  _ type: ObjectType, body: Data, reusing original: Data, rosterVersion: UInt64, epoch: UInt64 = 1,
  in harness: Harness
) throws -> Data {
  let now = harness.fleet.clock.unixSeconds
  let header = SignedObjectHeader(
    protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: Fleet.fleetID,
    uniqueID: try SignedObject(parsing: original).header.uniqueID, issuedAt: now, expiresAt: now + 600,
    epoch: epoch, rosterVersion: rosterVersion, signer: .developmentKey, audience: RosterVerifier.audience)
  return try SignedObject.sign(
    header: header, body: body, signers: [.identity(.developmentKey, harness.fleet.developmentKey)]
  ).encoded
}

/// Anyone holding a genuine roster ahead of the coordinator could repeat it: each object is raised once,
/// every refusal counted. Forks are raised every time.
@Test(.timeLimit(.minutes(1))) func aRefusedObjectIsRaisedOnce() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 3)
  try await publish([rosters[0]], to: harness)
  let checkpoint = try harness.fleet.checkpoint(of: rosters[1])
  for _ in 0..<5 {
    await expectRejection(.rosterOutOfOrder(basedOn: 2, current: 1)) {
      try await harness.queue.publishRoster(rosters[2].encoded)
    }
    await expectRejection(.rosterOutOfOrder(basedOn: 2, current: 1)) {
      try await harness.queue.publishRoster(try mirrored(rosters[2].encoded))
    }
    await expectRejection(.checkpoint(.object(.rosterStale))) {
      try await harness.queue.publishCheckpoint(checkpoint)
    }
  }
  #expect(
    harness.alerts.all == [
      .rosterRefused(reason: "not_based_on_current_roster", source: .publish, claimedVersion: 3),
      .rosterCheckpointRefused(reason: "roster_stale", source: .publish),
    ])
  #expect(
    rosterRejections(harness.queue) == [
      rejected("roster", "not_based_on_current_roster"): 10,
      rejected("roster-checkpoint", "roster_stale"): 5,
    ])
  try await publish([rosters[1]], to: harness)
  let other = try harness.fleet.successor(of: rosters[0]) { $0.minimumEngineVersion = "0.0.90" }
  for _ in 0..<2 {
    await expectRejection(.rosterOutOfOrder(basedOn: 1, current: 2)) {
      try await harness.queue.publishRoster(other.encoded)
    }
  }
  let fork = QueueAlert.rosterForkDetected(
    version: 2, held: rosters[1].contentHash.lowercaseHex, published: other.contentHash.lowercaseHex)
  #expect(
    harness.alerts.all.suffix(3) == [
      .rosterRefused(reason: "not_based_on_current_roster", source: .publish, claimedVersion: 2), fork, fork,
    ])
}

/// A refusal after the signatures verified means a key the roster names signed it: raised, and counted.
@Test(.timeLimit(.minutes(1))) func refusalsAfterTheSignaturesVerifyAreRaised() async throws {
  let harness = try Harness(trust: .production, published: false)
  try await publish([harness.fleet.roster], to: harness)
  let rosters = try chain(harness, 3)
  let byNode = try harness.fleet.sign(
    .roster, body: harness.fleet.encode(rosters[1].document), by: Fleet.mac, lifetime: 3600,
    audience: RosterVerifier.audience)
  let misaddressed = try harness.fleet.sign(
    .roster, body: harness.fleet.encode(rosters[1].document), by: Fleet.mac, lifetime: 3600,
    audience: Fleet.mac)
  let cases: [(Data, QueueRejection, String, UInt64)] = [
    (rosters[2].encoded, .rosterOutOfOrder(basedOn: 2, current: 1), "not_based_on_current_roster", 3),
    (byNode, .roster(.signersNotAuthorized), "signers_not_authorized", 2),
    (misaddressed, .roster(.object(.wrongAudience)), "wrong_audience", 2),
  ]
  for (object, rejection, reason, claimed) in cases {
    await expectRejection(rejection) { try await harness.queue.publishRoster(object) }
    #expect(
      harness.alerts.all.last == .rosterRefused(reason: reason, source: .publish, claimedVersion: claimed))
  }
  await expectRejection(.checkpoint(.object(.rosterStale))) {
    try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: rosters[1]))
  }
  #expect(harness.alerts.all.last == .rosterCheckpointRefused(reason: "roster_stale", source: .publish))
  #expect(harness.alerts.all.count == 4)
  #expect(rosterRejections(harness.queue).values.reduce(0, +) == 4)
}

// The row commits before the holder changes: a store failure leaves the coordinator on the old roster, and
// the same roster is accepted when sent again.
@Test(.timeLimit(.minutes(1))) func aRosterIsHeldOnlyOnceStored() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish([rosters[0]], to: harness)
  try harness.database.withConnection { connection in
    try connection.execute(
      "CREATE TEMP TRIGGER fail_roster BEFORE INSERT ON rosters BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.queue.publishRoster(rosters[1].encoded) }
  #expect(harness.roster.current?.roster.rosterVersion == 1)
  try harness.database.withConnection { try $0.execute("DROP TRIGGER temp.fail_roster") }
  try await publish([rosters[1]], to: harness)
}

@Test(.timeLimit(.minutes(1))) func aStoreFailureOnARosterIsNoticedOnceWithItsKind() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish([rosters[0]], to: harness)
  try harness.database.withConnection { connection in
    try connection.execute(
      "CREATE TEMP TRIGGER fail_roster BEFORE INSERT ON rosters BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  await expectRejection(.storeUnavailable) { try await harness.queue.publishRoster(rosters[1].encoded) }
  #expect(storeErrors(harness).map(\.kind) == ["constraint"])
}

// MARK: - What adopting a roster does

@Test(.timeLimit(.minutes(1))) func adoptingARosterAppliesItsBoundsAtOnce() async throws {
  let harness = try Harness(published: false)
  var narrow = Fleet.schedulingBounds
  narrow.offerTimeoutSeconds = TuningBound(min: 30, max: 45)
  let rosters = try chain(harness, 2) { version, document in
    document.scheduling = version == 2 ? narrow : Fleet.schedulingBounds
  }
  try await publish(rosters, to: harness)
  #expect(harness.queue.policy.offerTimeout == 45)
  let events = try harness.database.withConnection { connection in
    try connection.rows(
      "SELECT reason, coalesce(setting, '') FROM scheduling_policy_events ORDER BY sequence"
    ) {
      "\(try $0.text(0)) \(try $0.text(1))"
    }
  }
  #expect(events.last == "bounds_clamped offer_timeout_seconds")
  #expect(harness.alerts.all.contains { if case .schedulingSettingChanged = $0 { true } else { false } })
}

@Test(.timeLimit(.minutes(1))) func adoptingARosterCancelsTheQueuedJobsOfSuspendedSubmitters() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let theirs = try await harness.submit(by: Fleet.agent)
  let mine = try await harness.submit()
  try await publish([try suspending(Fleet.agent, after: harness.fleet.roster, in: harness)], to: harness)
  let job = try harness.database.withConnection { connection in
    try connection.row(
      "SELECT state || ' ' || state_reason FROM jobs WHERE lower(hex(job_id)) = ?1", [.text(theirs.jobID)]
    ) { try $0.text(0) }
  }
  #expect(job == "canceled submitter_not_active")
  #expect(try await harness.job(mine.jobID).state == .queued)
}

/// A queued job whose spec has expired by the time its submitter is suspended ends as the sweep would end it.
@Test(.timeLimit(.minutes(1))) func aSuspendedSubmittersExpiredJobEndsExpired() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let theirs = try await harness.submit(by: Fleet.agent, lifetime: 60)
  harness.clock.advance(by: 61)
  try await publish([try suspending(Fleet.agent, after: harness.fleet.roster, in: harness)], to: harness)
  let job = try harness.database.withConnection { connection in
    try connection.row(
      "SELECT state || ' ' || state_reason FROM jobs WHERE lower(hex(job_id)) = ?1", [.text(theirs.jobID)]
    ) { try $0.text(0) }
  }
  #expect(job == "expired spec_expired")
}

@Test(.timeLimit(.minutes(1))) func aWaitingClaimIsPlacedOnceARosterLetsTheNodeRunTheJob() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2) { _, document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].labels.append("gpu")
    }
  }
  try await publish([rosters[0]], to: harness)
  var gpu = Fleet.defaultSchedule
  gpu.nodeLabels = ["gpu"]
  let job = try await harness.submit(schedule: gpu)
  try await harness.heartbeat()
  let waiting = Task { try await harness.queue.claim(try harness.fleet.claim(waitSeconds: 25)) }
  try await eventually { await harness.queue.waitingClaims == 1 }
  try await publish([rosters[1]], to: harness)
  guard case .offer(let offer) = try await value(of: waiting) else { throw HarnessError.noOffer }
  #expect(offer.jobID == job.jobID)
}

// MARK: - Checkpoints

@Test(.timeLimit(.minutes(1))) func theNewestCheckpointOfTheCurrentRosterIsKept() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  await expectRejection(.rosterUnavailable) {
    try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: rosters[0]))
  }
  try await publish([rosters[0]], to: harness)
  await expectRejection(.checkpoint(.object(.rosterStale))) {
    try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: rosters[1]))
  }
  let newer = try harness.fleet.checkpoint(of: rosters[0])
  let older = try harness.fleet.checkpoint(of: rosters[0], issuedAt: Fleet.start - 60)
  #expect(try await harness.queue.publishCheckpoint(newer).checkpointIssuedAt == Fleet.start)
  #expect(try await harness.queue.publishCheckpoint(older).checkpointIssuedAt == Fleet.start)
  #expect(try await harness.queue.publishCheckpoint(newer).checkpointIssuedAt == Fleet.start)
  await expectRejection(.checkpoint(.object(.replayed))) {
    try await harness.queue.publishCheckpoint(try mirrored(newer))
  }
  harness.clock.advance(by: 3600)
  #expect(try await harness.queue.publishCheckpoint(newer).checkpointIssuedAt == Fleet.start)
  #expect(
    try harness.scalar(
      "SELECT count(*) FROM development_key_acceptances WHERE object_type = 'roster-checkpoint'") == 2)
  // A new roster is not current until a checkpoint names it.
  #expect(try await publish([rosters[1]], to: harness)?.checkpointIssuedAt == nil)
  await expectRejection(.checkpoint(.rosterNotCurrent)) {
    try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: rosters[0]))
  }
  // The mirrored checkpoint is a copy anyone could send; one of the older roster signed an hour after the
  // next roster was issued is not.
  #expect(
    harness.alerts.all.filter { if case .rosterCheckpointRefused = $0 { true } else { false } } == [
      .rosterCheckpointRefused(reason: "roster_stale", source: .publish),
      .rosterCheckpointRefused(reason: "roster_not_current", source: .publish),
    ])
}

@Test(.timeLimit(.minutes(1))) func staleRostersAreRaisedOncePerBoundCrossed() async throws {
  let harness = try Harness(published: false)
  try await harness.queue.sweep()
  #expect(harness.alerts.everything.isEmpty)
  try await publish([harness.fleet.roster], to: harness)
  try await harness.queue.sweep()
  try await harness.queue.sweep()
  #expect(
    harness.alerts.everything == [
      .rosterStale(ageSeconds: nil, boundSeconds: 900), .rosterStale(ageSeconds: nil, boundSeconds: 86_400),
    ])
  _ = try await harness.queue.publishCheckpoint(try harness.fleet.checkpoint(of: harness.fleet.roster))
  try await harness.sweep(after: 900)
  #expect(harness.alerts.everything.count == 2)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.everything.last == .rosterStale(ageSeconds: 901, boundSeconds: 900))
  try await harness.sweep(after: 86_400 - 901)
  #expect(harness.alerts.everything.count == 3)
  try await harness.sweep(after: 1)
  #expect(harness.alerts.everything.last == .rosterStale(ageSeconds: 86_401, boundSeconds: 86_400))
  #expect(harness.alerts.everything.count == 4)
}

// MARK: - Delivery with heartbeats

@Test(.timeLimit(.minutes(1))) func aHeartbeatReplyCarriesTheRostersAfterTheNodesOwn() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 4)
  try await publish(rosters, to: harness)
  func delivered(at version: UInt64) async throws -> RosterDelivery {
    try await harness.queue.heartbeat(try harness.fleet.heartbeat(rosterVersion: version)).roster
  }
  #expect(
    try await delivered(at: 0)
      == RosterDelivery(rosters: rosters.map(\.encoded), rosterVersion: 4, checkpoint: nil))
  #expect(try await delivered(at: 2).rosters == rosters.suffix(2).map(\.encoded))
  #expect(try await delivered(at: 4).rosters.isEmpty)
  await expectRejection(.object(.rosterStale)) {
    try await harness.queue.heartbeat(try harness.fleet.heartbeat(rosterVersion: 5))
  }
  let checkpoint = try harness.fleet.checkpoint(of: rosters[3])
  _ = try await harness.queue.publishCheckpoint(checkpoint)
  #expect(try await delivered(at: 4) == RosterDelivery(rosters: [], rosterVersion: 4, checkpoint: checkpoint))
}

/// A repeat is answered only while its signer is in standing now, not when it signed.
@Test(.timeLimit(.minutes(1))) func aRepeatIsRefusedOnceItsSignerHasExpired() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let spec = try harness.fleet.jobSpec()
  _ = try await harness.submit(spec)
  let expiring = try harness.fleet.successor(of: harness.fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].expires = Fleet.start + 10
    }
  }
  try await publish([expiring], to: harness)
  guard case .existing = try await harness.queue.submit(spec) else {
    Issue.record("not answered as a repeat")
    return
  }
  harness.clock.advance(by: 20)
  await expectRejection(.object(.signerExpired)) { try await harness.queue.submit(spec) }
}

/// Only the refusal of a heartbeat or a directory request carries rosters. A directory request refused for its
/// grants carries none: reading the rosters is what `roster.read` allows.
@Test(.timeLimit(.minutes(1))) func onlyAHeartbeatsOrDirectoryRequestsRefusalCarriesRosters() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  for rejection in [
    QueueRejection.object(.signerNotActive), .object(.signerExpired), .object(.replayed),
    .permissionDenied(.permissionNotGranted), .rosterChanged(checked: 1, current: 2), .object(.staleEpoch),
  ] {
    #expect(await harness.queue.delivery(forRefused: try harness.fleet.heartbeat(), rejection) != nil)
    let directory = await harness.queue.delivery(forRefused: try harness.fleet.directoryRequest(), rejection)
    if case .permissionDenied = rejection {
      #expect(directory == nil)
    } else {
      #expect(directory != nil)
    }
    #expect(await harness.queue.delivery(forRefused: try harness.fleet.claim(), rejection) == nil)
    #expect(await harness.queue.delivery(forRefused: try harness.fleet.jobSpec(), rejection) == nil)
    #expect(await harness.queue.delivery(forRefused: try harness.fleet.publishedPrekey(), rejection) == nil)
  }
  #expect(
    await harness.queue.delivery(forRefused: try harness.fleet.directoryRequest(), .staleHeartbeat) == nil)
}

/// A node no longer permitted is told why, with the roster that says so; a suspended one, or a heartbeat whose
/// signatures do not verify, is told the reason alone.
@Test(.timeLimit(.minutes(1))) func onlyAnAuthenticatedRefusalCarriesRosters() async throws {
  let harness = try Harness(published: false)
  try await publish([harness.fleet.roster], to: harness)
  let accepted = try harness.fleet.heartbeat()
  _ = try await harness.queue.heartbeat(accepted)
  let later = try harness.fleet.heartbeat(issuedAt: Fleet.start - 30)
  let suspended = try suspending(Fleet.mac, after: harness.fleet.roster, in: harness)
  let cases: [(QueueRejection, Data, [VerifiedRoster]?)] = [
    (.object(.replayed), accepted, []),
    (.staleHeartbeat, later, []),
    (.object(.invalidSignature), try harness.fleet.heartbeat(signingKey: SoftwareCompositeSigningKey()), nil),
    (
      .object(.unknownSigner),
      try harness.fleet.sign(
        .heartbeat, body: Data("{}".utf8), by: "stranger", signingKey: SoftwareCompositeSigningKey()), nil
    ),
    (
      .object(.wrongFleet),
      try harness.fleet.sign(.heartbeat, body: Data("{}".utf8), by: Fleet.mac, fleetID: UUID()), nil
    ),
  ]
  for (rejection, heartbeat, rosters) in cases {
    await expectRejection(rejection) { try await harness.queue.heartbeat(heartbeat) }
    #expect(
      await harness.queue.delivery(forRefused: heartbeat, rejection)?.rosters
        == rosters.map { $0.map(\.encoded) })
  }
  try await publish([suspended], to: harness)
  let refused = try harness.fleet.heartbeat()
  await expectRejection(.object(.signerNotActive)) { try await harness.queue.heartbeat(refused) }
  #expect(await harness.queue.delivery(forRefused: refused, .object(.signerNotActive)) == nil)
}

/// Only a signer the coordinator's current roster still lets read the rosters is sent them with a refusal: an
/// active `node` for a heartbeat, an active holder of `roster.read` for a directory request. A suspended or revoked
/// one is told the reason alone, under an epoch it has fallen behind too, since the epoch is checked before its
/// standing; once a roster reinstates it, it catches up.
@Test(.timeLimit(.minutes(1)), arguments: [IdentityStatus.suspended, .revoked])
func aSignerOutOfStandingIsSentNoRosters(status: IdentityStatus) async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 3) { version, document in
    for index in document.identities.indices
    where [Fleet.mac, Fleet.agent].contains(document.identities[index].id) {
      document.identities[index].status = version == 2 ? status : .active
    }
  }
  try await publish(Array(rosters.prefix(2)), to: harness)
  let heartbeat = try harness.fleet.heartbeat(rosterVersion: 2)
  await expectRejection(.object(.signerNotActive)) { try await harness.queue.heartbeat(heartbeat) }
  #expect(await harness.queue.delivery(forRefused: heartbeat, .object(.signerNotActive)) == nil)
  let body = try harness.fleet.encode(
    HeartbeatBody(
      capacity: Fleet.defaultCapacity, running: [],
      clock: harness.fleet.heartbeatClock(.ok, highWater: harness.clock.unixSeconds)))
  let behind = try harness.fleet.sign(.heartbeat, body: body, by: Fleet.mac, epoch: 0, rosterVersion: 0)
  await expectRejection(.object(.staleEpoch)) { try await harness.queue.heartbeat(behind) }
  #expect(await harness.queue.delivery(forRefused: behind, .object(.staleEpoch)) == nil)
  for signer in [Fleet.agent, Fleet.mac] {
    let request = try harness.fleet.directoryRequest(by: signer, rosterVersion: 2)
    await expectRejection(.object(.signerNotActive)) { _ = try await harness.queue.readDirectory(request) }
    #expect(await harness.queue.delivery(forRefused: request, .object(.signerNotActive)) == nil)
    let stale = try harness.fleet.directoryRequest(by: signer, epoch: 0, rosterVersion: 0)
    await expectRejection(.object(.staleEpoch)) { _ = try await harness.queue.readDirectory(stale) }
    #expect(await harness.queue.delivery(forRefused: stale, .object(.staleEpoch)) == nil)
  }
  // Reinstated, the node behind on the epoch catches up from version 1 again.
  try await publish([rosters[2]], to: harness)
  #expect(
    await harness.queue.delivery(forRefused: behind, .object(.staleEpoch))
      == RosterDelivery(rosters: rosters.map(\.encoded), rosterVersion: 3, checkpoint: nil))
}

/// A heartbeat is answered with rosters only for a `node`, and a directory request only for a holder of
/// `roster.read`, whatever either was refused for.
@Test(.timeLimit(.minutes(1))) func aRefusalCarriesRostersOnlyToThoseThatMayReadThem() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2) { _, document in
    for index in document.identities.indices where document.identities[index].id == Fleet.agent {
      document.identities[index].bindings = []
    }
  }
  try await publish(rosters, to: harness)
  let body = try harness.fleet.encode(
    HeartbeatBody(
      capacity: Fleet.defaultCapacity, running: [],
      clock: harness.fleet.heartbeatClock(.ok, highWater: harness.clock.unixSeconds)))
  let byLaptop = try harness.fleet.sign(.heartbeat, body: body, by: Fleet.laptop, epoch: 0, rosterVersion: 0)
  #expect(await harness.queue.delivery(forRefused: byLaptop, .object(.staleEpoch)) == nil)
  let ungranted = try harness.fleet.directoryRequest(by: Fleet.agent, epoch: 0, rosterVersion: 0)
  await expectRejection(.object(.staleEpoch)) { _ = try await harness.queue.readDirectory(ungranted) }
  #expect(await harness.queue.delivery(forRefused: ungranted, .object(.staleEpoch)) == nil)
  let granted = try harness.fleet.directoryRequest(by: Fleet.laptop, epoch: 0, rosterVersion: 0)
  await expectRejection(.object(.staleEpoch)) { _ = try await harness.queue.readDirectory(granted) }
  #expect(
    await harness.queue.delivery(forRefused: granted, .object(.staleEpoch))
      == RosterDelivery(rosters: rosters.map(\.encoded), rosterVersion: 2, checkpoint: nil))
}

/// A node with no roster signs under version 0 and epoch 0; once the fleet's epoch has risen above that, its
/// heartbeat is refused as `stale_epoch`, which comes after the signatures verify, so the refusal carries the
/// chain from version 1 and the node catches up. One whose signatures do not verify is told nothing.
@Test(.timeLimit(.minutes(1))) func aHeartbeatRefusedForAStaleEpochCarriesTheChain() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish(rosters, to: harness)
  let body = try harness.fleet.encode(
    HeartbeatBody(
      capacity: Fleet.defaultCapacity, running: [],
      clock: harness.fleet.heartbeatClock(.ok, highWater: harness.clock.unixSeconds)))
  let behind = try harness.fleet.sign(.heartbeat, body: body, by: Fleet.mac, epoch: 0, rosterVersion: 0)
  await expectRejection(.object(.staleEpoch)) { try await harness.queue.heartbeat(behind) }
  #expect(
    await harness.queue.delivery(forRefused: behind, .object(.staleEpoch))
      == RosterDelivery(rosters: rosters.map(\.encoded), rosterVersion: 2, checkpoint: nil))
  let forged = try harness.fleet.sign(
    .heartbeat, body: body, by: Fleet.mac, epoch: 0, rosterVersion: 0,
    signingKey: SoftwareCompositeSigningKey())
  await expectRejection(.object(.invalidSignature)) { try await harness.queue.heartbeat(forged) }
  #expect(await harness.queue.delivery(forRefused: forged, .object(.invalidSignature)) == nil)
}

/// The epoch is checked before the time window, so a refusal carries rosters only for a heartbeat within its
/// validity on the coordinator's clock: a captured old heartbeat is not a lasting token for fetching rosters.
@Test(.timeLimit(.minutes(1)), arguments: [QueueRejection.object(.staleEpoch), .object(.signerNotActive)])
func aRefusedHeartbeatOutsideItsValidityCarriesNoRosters(rejection: QueueRejection) async throws {
  let harness = try Harness(published: false)
  try await publish(try chain(harness, 2), to: harness)
  let body = try harness.fleet.encode(
    HeartbeatBody(
      capacity: Fleet.defaultCapacity, running: [],
      clock: harness.fleet.heartbeatClock(.ok, highWater: harness.clock.unixSeconds)))
  let now = harness.clock.unixSeconds
  let tolerance = SignedObjectVerifier.clockTolerance
  let stale = { (issuedAt: Int64) in
    try harness.fleet.sign(
      .heartbeat, body: body, by: Fleet.mac, issuedAt: issuedAt, epoch: 0, rosterVersion: 0)
  }
  let lastValid = try stale(now - 60 - tolerance)
  let expired = try stale(now - 61 - tolerance)
  let earliestValid = try stale(now + tolerance)
  let notYetValid = try stale(now + tolerance + 1)
  #expect(await harness.queue.delivery(forRefused: lastValid, rejection) != nil)
  #expect(await harness.queue.delivery(forRefused: earliestValid, rejection) != nil)
  #expect(await harness.queue.delivery(forRefused: expired, rejection) == nil)
  #expect(await harness.queue.delivery(forRefused: notYetValid, rejection) == nil)
  // Answered as the receipt check would: a node whose clock is out of step learns that, not a reason it cannot
  // act on without the rosters it was not sent.
  #expect(await harness.queue.refusal(forRefused: lastValid, rejection) == rejection)
  #expect(await harness.queue.refusal(forRefused: earliestValid, rejection) == rejection)
  #expect(await harness.queue.refusal(forRefused: expired, rejection) == .object(.expired))
  #expect(await harness.queue.refusal(forRefused: notYetValid, rejection) == .object(.notYetValid))
  // Refusals that carry no rosters stand, whatever the time.
  #expect(
    await harness.queue.refusal(forRefused: expired, .object(.invalidSignature)) == .object(.invalidSignature)
  )
}

/// A heartbeat checked under the roster held before one was adopted is told of the new roster with its refusal,
/// so the node can apply it before sending the heartbeat again.
@Test(.timeLimit(.minutes(1))) func aHeartbeatRefusedForARosterChangeCarriesTheNewRoster() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 2)
  try await publish([rosters[0]], to: harness)
  let heartbeat = try harness.fleet.heartbeat()
  let request = try harness.checked(heartbeat, as: .heartbeat, body: HeartbeatBody.self)
  try await publish([rosters[1]], to: harness)
  await expectRejection(.rosterChanged(checked: 1, current: 2)) {
    try await harness.queue.heartbeat(request, listing: request.body.running)
  }
  #expect(
    await harness.queue.delivery(forRefused: heartbeat, .rosterChanged(checked: 1, current: 2))
      == RosterDelivery(rosters: [rosters[1].encoded], rosterVersion: 2, checkpoint: nil))
  #expect(try await harness.queue.heartbeat(heartbeat).roster.rosters == [rosters[1].encoded])
}

/// An ungranted node is told why with its roster; an expired one, which the roster no longer lets read rosters,
/// is told the reason alone.
@Test(.timeLimit(.minutes(1))) func anUngrantedNodeIsToldWithItsRosterAndAnExpiredOneIsNot() async throws {
  let harness = try Harness(published: false)
  let rosters = try chain(harness, 3) { version, document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      if version == 2 { document.identities[index].expires = Fleet.start - 1 }
      if version == 3 {
        document.identities[index].expires = nil
        document.identities[index].bindings = []
      }
    }
  }
  try await publish(Array(rosters.prefix(2)), to: harness)
  let expired = try harness.fleet.heartbeat()
  await expectRejection(.object(.signerExpired)) { try await harness.queue.heartbeat(expired) }
  #expect(await harness.queue.delivery(forRefused: expired, .object(.signerExpired)) == nil)
  try await publish([rosters[2]], to: harness)
  let ungranted = try harness.fleet.heartbeat(rosterVersion: 2)
  do {
    _ = try await harness.queue.heartbeat(ungranted)
    Issue.record("an ungranted heartbeat was accepted")
  } catch {
    guard case .permissionDenied = error else { throw error }
    #expect(await harness.queue.delivery(forRefused: ungranted, error)?.rosters == [rosters[2].encoded])
  }
}

import CerebryteEnrollment
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import cerebryte_dev

private let relayID = "5e4f3021120300ffeeddccbbaa998877"

/// A development fleet from `fleet init` whose roster 2 adds worker nodes and names a relay, with these relay marks,
/// unless told not to, when it has neither: `mac-b` and `mac-a`, active and marked, listed out of order; `mac-c`,
/// marked but suspended; `mac-d`, marked and expiring 100 s after the start; and `mac-e`, active and unmarked. Roster 2
/// is signed at the start, with its relay admission record when it names a relay.
private struct RelayFleet {
  let root: TemporaryDirectory
  let state: TemporaryDirectory
  let directory: String
  let keys: [String: SoftwareCompositeSigningKey]
  /// The relay admission record `roster sign` wrote with roster 2.
  let rosterRecord: String?

  init(namingARelay: Bool = true) throws {
    root = try TemporaryDirectory()
    state = try TemporaryDirectory()
    directory = root.file("fleet")
    _ = try DevelopmentFleet.initialize(
      fleetDirectory: directory, coordinatorStateDirectory: state.path, at: Fleet.start)
    let latest = try DevelopmentFleet.latestRoster(in: directory)
    var next = latest.document
    next.version = 2
    next.previousHash = latest.contentHash
    if namingARelay { next.relay = RosterRelay(id: relayID, origins: ["https://relay.example.com"]) }
    var keys: [String: SoftwareCompositeSigningKey] = [:]
    for (id, uses, status, expires) in [
      ("mac-b", [.route], .active, nil), ("mac-a", [.route, .push], .active, nil),
      ("mac-c", [.route], .suspended, nil), ("mac-d", [.route], .active, Fleet.start + 100),
      ("mac-e", nil, .active, nil),
    ] as [(String, [RelayUse]?, IdentityStatus, Int64?)] {
      let key = try SoftwareCompositeSigningKey()
      keys[id] = key
      next.identities.append(
        RosterIdentity(
          id: id, kind: .node, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: key.publicKey.rawRepresentation,
            protection: KeyProtection(mldsa: .software, ecdsa: .software)),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)], status: status, expires: expires,
          capacityCaps: CapacityCaps(memoryBytes: 8 << 30, cpuMillis: 4_000), relay: namingARelay ? uses : nil
        ))
    }
    self.keys = keys
    try DevelopmentFleet.encoded(next).write(to: URL(fileURLWithPath: "\(directory)/roster-2.json"))
    rosterRecord = try DevelopmentFleet.signRosterFile(
      fleetDirectory: directory, document: "\(directory)/roster-2.json",
      previous: "\(directory)/roster-1.cbo",
      output: "\(directory)/roster-2.cbo", at: Fleet.start)
  }

  func file(_ name: String) -> String { "\(directory)/\(name)" }

  func read(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

  /// The entry a record lists for `id`, written out from the keys the fleet made, not from the roster.
  func entry(_ id: String, _ uses: [RelayUse]) throws -> RelayAdmission.Entry {
    RelayAdmission.Entry(id: id, identityKey: try #require(keys[id]).publicKey.rawRepresentation, uses: uses)
  }

  /// The relay admission records in the fleet directory, by path, but the one written with roster 2.
  func records() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory).map(file).filter {
      $0.hasPrefix(file("relay-admission-")) && $0 != rosterRecord
    }
  }

  /// Verifies `record` as a holder of the newest roster in the fleet directory would, at `now`, and records it.
  func verify(_ record: Data, at now: Int64) throws -> VerifiedRelayAdmission {
    let key = try DevelopmentFleet.loadKey(fleetDirectory: directory)
    let current = try #require(try DevelopmentFleet.verifiedChain(in: directory, key: key).last)
    let verifier = RelayAdmissionVerifier(
      fleetID: current.document.fleetID, trust: .insecureDevelopment(developmentKey: key.publicKey),
      clock: ManualClock(now), replayStore: InMemoryReplayStore())
    return try verifier.commit(
      try verifier.check(record, current: current, highestEpochSeen: current.document.epoch, held: nil))
  }
}

/// A record is signed by the development key alone, for the relay the roster names, under its version and epoch, and
/// lists exactly the roster's marked identities that are active and unexpired when it is issued, sorted by id, with
/// their identity keys and marks: what a holder of the roster verifies. `--roster` names the roster to sign for.
@Test(.timeLimit(.minutes(1))) func aRecordIsTheRostersProjectionAndVerifies() throws {
  let fleet = try RelayFleet()
  let signed = try DevelopmentFleet.signRelayAdmissionFile(
    fleetDirectory: fleet.directory, roster: nil, output: nil, lifetime: 3600, at: Fleet.start + 100)
  #expect(signed.path == fleet.file("relay-admission-2-\(Fleet.start + 100).cbo"))
  #expect(try fleet.read(signed.path) == signed.object)
  #expect(signed.rosterVersion == 2 && signed.identities == 3 && signed.lifetime == 3600)
  let header = try SignedObject(parsing: signed.object).header
  #expect(header.objectType == .relayAdmission && header.signer == .developmentKey)
  #expect(header.presenceSigner == nil && header.audience == "relay:\(relayID)")
  #expect(header.rosterVersion == 2 && header.epoch == 1)
  #expect(header.issuedAt == Fleet.start + 100 && header.expiresAt == Fleet.start + 3700)
  let verified = try fleet.verify(signed.object, at: Fleet.start + 100)
  #expect(verified.acceptedUnderDevelopmentKey && verified.rosterVersion == 2)
  #expect(
    verified.identities == [
      try fleet.entry("mac-a", [.route, .push]), try fleet.entry("mac-b", [.route]),
      try fleet.entry("mac-d", [.route]),
    ])

  // A second later mac-d has expired. The roster --roster names is the same one.
  let later = try DevelopmentFleet.signRelayAdmissionFile(
    fleetDirectory: fleet.directory, roster: fleet.file("roster-2.cbo"), output: fleet.root.file("later.cbo"),
    lifetime: 3600, at: Fleet.start + 101)
  #expect(try fleet.read(fleet.root.file("later.cbo")) == later.object && later.identities == 2)
  #expect(
    try fleet.verify(later.object, at: Fleet.start + 101).identities == [
      try fleet.entry("mac-a", [.route, .push]), try fleet.entry("mac-b", [.route]),
    ])

  // Never a file replaced. A second record of the roster in the same second would be admission_conflict, so the
  // default file there refuses one, wherever --output puts it.
  for output in [nil, fleet.root.file("elsewhere.cbo")] {
    #expect(throws: DevelopmentFleetError.relayAdmissionSignedThisSecond(signed.path)) {
      try DevelopmentFleet.signRelayAdmissionFile(
        fleetDirectory: fleet.directory, roster: nil, output: output, lifetime: 3600, at: Fleet.start + 100)
    }
  }
  #expect(try fleet.read(signed.path) == signed.object)
  #expect(!FileManager.default.fileExists(atPath: fleet.root.file("elsewhere.cbo")))
}

/// However the records of one second are written, to the fleet directory or to `--output`, only the first is signed:
/// a record written to `--output` leaves its copy in the default file, which refuses the rest.
@Test(.timeLimit(.minutes(1))) func onlyOneRecordOfARosterIsSignedInASecond() throws {
  for (first, second) in [
    ("elsewhere-1.cbo", nil), (nil, "elsewhere-1.cbo"), ("elsewhere-1.cbo", "elsewhere-2.cbo"),
  ] as [(String?, String?)] {
    let fleet = try RelayFleet()
    let ownPath = fleet.file("relay-admission-2-\(Fleet.start + 1).cbo")
    let signed = try DevelopmentFleet.signRelayAdmissionFile(
      fleetDirectory: fleet.directory, roster: nil, output: first.map(fleet.root.file), lifetime: 3600,
      at: Fleet.start + 1)
    #expect(FileManager.default.contents(atPath: ownPath) == signed.object)
    #expect(try fleet.read(signed.path) == signed.object)
    #expect(throws: DevelopmentFleetError.relayAdmissionSignedThisSecond(ownPath)) {
      try DevelopmentFleet.signRelayAdmissionFile(
        fleetDirectory: fleet.directory, roster: nil, output: second.map(fleet.root.file), lifetime: 3600,
        at: Fleet.start + 1)
    }
    if let second { #expect(!FileManager.default.fileExists(atPath: fleet.root.file(second))) }
    #expect(FileManager.default.contents(atPath: ownPath) == signed.object)
  }
}

/// A roster that names no relay gives a record no audience: refused, `no_relay`, and nothing is written.
@Test(.timeLimit(.minutes(1))) func aRosterNamingNoRelayIsRefused() throws {
  let fleet = try RelayFleet(namingARelay: false)
  #expect(throws: DevelopmentFleetError.noRelay(2)) {
    try DevelopmentFleet.signRelayAdmissionFile(
      fleetDirectory: fleet.directory, roster: nil, output: nil, lifetime: 3600, at: Fleet.start)
  }
  #expect(try fleet.records().isEmpty)
  #expect(
    DevelopmentFleetError.noRelay(2).description
      == "no_relay: roster 2 names no relay, so no relay admission record has an audience; add a `relay` record "
      + "to a later roster first; nothing was written")
}

/// The development key signs only for a roster of its own fleet that verifies under development trust: a production
/// roster, another development fleet's, and one this fleet's own key signed for another fleet id, which is checked
/// under the fleet's id and never its own header's, are refused, and nothing is written.
@Test(.timeLimit(.minutes(1))) func aRosterNotUnderTheFleetsDevelopmentTrustIsRefused() throws {
  let fleet = try RelayFleet()
  let production = try Fleet(trust: .production)
  let other = try Fleet(trust: .development, keys: .fresh)
  var foreign = try StrictJSONBody.decode(
    RosterDocument.self, from: try fleet.read(fleet.file("roster-2.json")))
  foreign.fleetID = Fleet.otherFleetID
  let foreignRoster = try DevelopmentFleet.signRoster(
    try DevelopmentFleet.encoded(foreign), previous: try fleet.read(fleet.file("roster-1.cbo")),
    key: try DevelopmentFleet.loadKey(fleetDirectory: fleet.directory), at: Fleet.start)
  for (name, roster, reason) in [
    ("production-1.cbo", production.roster.encoded, nil),
    ("production-2.cbo", try production.relayRoster(after: production.roster).encoded, nil),
    ("other-2.cbo", try other.relayRoster(after: other.roster).encoded, nil),
    ("foreign-2.cbo", foreignRoster, "wrong_fleet"),
  ] as [(String, Data, String?)] {
    let path = fleet.root.file(name)
    try roster.write(to: URL(fileURLWithPath: path))
    #expect {
      try DevelopmentFleet.signRelayAdmissionFile(
        fleetDirectory: fleet.directory, roster: path, output: nil, lifetime: 3600, at: Fleet.start)
    } throws: { error in
      guard case .notADevelopmentRoster(let refused, let refusal) = error as? DevelopmentFleetError else {
        return false
      }
      return refused == path && reason.map { $0 == refusal } ?? true
    }
  }
  #expect(try fleet.records().isEmpty)
}

/// A record is valid for 1 s to a day, 3600 s unless told otherwise; any other lifetime writes nothing.
@Test(.timeLimit(.minutes(1))) func aRecordsLifetimeIsOneSecondToADay() throws {
  let fleet = try RelayFleet()
  #expect(try RelayCommand.Admission.Sign.parse(["--dir", fleet.directory]).lifetime == 3600)
  for lifetime in [0, -1, 86_401, .max] as [Int64] {
    #expect(throws: DevelopmentFleetError.invalidRelayAdmissionLifetime(lifetime)) {
      try DevelopmentFleet.signRelayAdmissionFile(
        fleetDirectory: fleet.directory, roster: nil, output: nil, lifetime: lifetime, at: Fleet.start)
    }
  }
  #expect(try fleet.records().isEmpty)
  for (offset, lifetime) in [(1, 1), (2, 86_400)] as [(Int64, Int64)] {
    let signed = try DevelopmentFleet.signRelayAdmissionFile(
      fleetDirectory: fleet.directory, roster: nil, output: nil, lifetime: lifetime, at: Fleet.start + offset)
    #expect(try SignedObject(parsing: signed.object).header.expiresAt == Fleet.start + offset + lifetime)
    _ = try fleet.verify(signed.object, at: Fleet.start + offset)
  }
}

/// `--send` sends a record the coordinator refused `verification_busy` again as exactly the bytes it wrote, never a
/// record signed again, which at the same roster version and second would be `admission_conflict`.
@Test(.timeLimit(.minutes(1))) func aRecordRefusedBusyIsSentAgainAsTheSameBytes() async throws {
  let fleet = try RelayFleet()
  let signed = try DevelopmentFleet.signRelayAdmissionFile(
    fleetDirectory: fleet.directory, roster: nil, output: nil, lifetime: 3600, at: Fleet.start + 1)
  let coordinator = try ScriptedCoordinator.at(
    port: 9201, refusing: [LoopbackCoordinator.relayAdmissionEndpoint: [(503, "verification_busy")]])
  let slept = Mutex<[Duration]>([])
  try await coordinator.publishRelayAdmission(
    signed.object, writtenAt: signed.path, fleetDirectory: fleet.directory
  ) { wait in slept.withLock { $0.append(wait) } }
  let seen = ScriptedCoordinator.seen(port: 9201)
  let written = try fleet.read(signed.path)
  #expect(seen.map(\.line) == Array(repeating: "PUT /relay/admission", count: 2))
  #expect(seen.map(\.body) == [written, written])
  #expect(written == signed.object)
  #expect(slept.withLock { $0 } == [.seconds(1)])
}

/// A status change to a roster naming a relay writes the roster's record too, and `--send` publishes the roster, its
/// checkpoint, then the record, each the bytes written; a roster naming none has no record.
@Test(.timeLimit(.minutes(1))) func aStatusChangeToARelayRosterPublishesItsRecordAfterIt() async throws {
  let fleet = try RelayFleet()
  let change = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.directory, id: "mac-b", status: .suspended, at: Fleet.start + 5)
  #expect(change.rosterVersion == 3)
  let record = try #require(change.relayAdmission)
  #expect(record == fleet.file("relay-admission-3-\(Fleet.start + 5).cbo"))
  let verified = try fleet.verify(try fleet.read(record), at: Fleet.start + 5)
  #expect(verified.rosterVersion == 3 && verified.issuedAt == Fleet.start + 5)
  #expect(
    verified.identities == [
      try fleet.entry("mac-a", [.route, .push]), try fleet.entry("mac-d", [.route]),
    ])

  try await FleetCommand.SetStatus.publish(
    change, fleetDirectory: fleet.directory, to: try ScriptedCoordinator.at(port: 9202, refusing: [:]))
  let seen = ScriptedCoordinator.seen(port: 9202)
  #expect(seen.map(\.line) == ["PUT /roster", "PUT /roster/checkpoint", "PUT /relay/admission"])
  #expect(
    seen.map(\.body) == [
      try fleet.read(change.roster), try fleet.read(change.checkpoint), try fleet.read(record),
    ])

  let plain = try RelayFleet(namingARelay: false)
  let unrelayed = try DevelopmentFleet.setStatus(
    fleetDirectory: plain.directory, id: "mac-b", status: .suspended, at: Fleet.start)
  #expect(unrelayed.relayAdmission == nil)
  #expect(try plain.records().isEmpty)
  try await FleetCommand.SetStatus.publish(
    unrelayed, fleetDirectory: plain.directory, to: try ScriptedCoordinator.at(port: 9203, refusing: [:]))
  #expect(ScriptedCoordinator.seen(port: 9203).map(\.line) == ["PUT /roster", "PUT /roster/checkpoint"])
}

/// `--send` sends the roster and the checkpoint the coordinator refused `verification_busy` again too, as the bytes
/// written, and goes on to the record once each is taken.
@Test(.timeLimit(.minutes(1))) func aStatusChangeRefusedBusyIsSentAgainAsTheSameBytes() async throws {
  let fleet = try RelayFleet()
  let change = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.directory, id: "mac-b", status: .suspended, at: Fleet.start)
  let busy = [(status: 503, reason: "verification_busy")]
  let coordinator = try ScriptedCoordinator.at(
    port: 9206, refusing: ["/roster": busy, "/roster/checkpoint": busy])
  let slept = Mutex<[Duration]>([])
  try await FleetCommand.SetStatus.publish(change, fleetDirectory: fleet.directory, to: coordinator) {
    wait in
    slept.withLock { $0.append(wait) }
  }
  let seen = ScriptedCoordinator.seen(port: 9206)
  #expect(
    seen.map(\.line) == [
      "PUT /roster", "PUT /roster", "PUT /roster/checkpoint", "PUT /roster/checkpoint",
      "PUT /relay/admission",
    ])
  let roster = try fleet.read(change.roster)
  let checkpoint = try fleet.read(change.checkpoint)
  let record = try fleet.read(try #require(change.relayAdmission))
  #expect(seen.map(\.body) == [roster, roster, checkpoint, checkpoint, record])
  #expect(slept.withLock { $0 } == [.seconds(1), .seconds(1)])
}

/// A refused roster stops the publication before the record; a refused record fails the command, and the command it
/// names sends the same file again.
@Test(.timeLimit(.minutes(1))) func aRefusedPublicationStopsAndARefusedRecordIsNamed() async throws {
  let fleet = try RelayFleet()
  let change = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.directory, id: "mac-b", status: .suspended, at: Fleet.start)
  let refusingRoster = try ScriptedCoordinator.at(
    port: 9204, refusing: ["/roster": [(409, "roster_conflict")]])
  await #expect(throws: (any Error).self) {
    try await FleetCommand.SetStatus.publish(change, fleetDirectory: fleet.directory, to: refusingRoster)
  }
  #expect(ScriptedCoordinator.seen(port: 9204).map(\.line) == ["PUT /roster"])

  let refusing = try ScriptedCoordinator.at(
    port: 9205, refusing: [LoopbackCoordinator.relayAdmissionEndpoint: [(409, "roster_not_current")]])
  await #expect(throws: (any Error).self) {
    try await FleetCommand.SetStatus.publish(change, fleetDirectory: fleet.directory, to: refusing)
  }
  #expect(
    ScriptedCoordinator.seen(port: 9205).map(\.line) == [
      "PUT /roster", "PUT /roster/checkpoint", "PUT /relay/admission",
    ])
  let record = try #require(change.relayAdmission)
  #expect(
    refusing.resendCommand(forRelayAdmissionAt: record)
      == "curl -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' --data-binary @'\(record)' "
      + "'http://127.0.0.1:9205/relay/admission'")
  #expect(
    refusing.resendCommand(forRelayAdmissionAt: "/fleet/it's.cbo").contains(
      #"--data-binary @'/fleet/it'\''s.cbo' "#))
}

/// A record not published is named with what to do: sent again as the same file after a refusal of the moment, a
/// 5xx, or when no answer came, and signed anew after a refusal it would meet again, for which a resend cannot succeed.
@Test(.timeLimit(.minutes(1))) func aRecordNotPublishedIsSentAgainOnlyWhenThatCanSucceed() throws {
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9208")
  let record = "/fleet/relay-admission-3-1800000000.cbo"
  func note(_ refusal: (Int, String)?) -> String {
    coordinator.notPublishedNote(
      refusal: refusal.map { ($0.0, Data(#"{"reason":"\#($0.1)"}"#.utf8)) }, writtenAt: record,
      fleetDirectory: "/fleet")
  }
  let resend = coordinator.resendCommand(forRelayAdmissionAt: record)
  for refusal in [
    nil, (503, "verification_busy"), (503, "store_unavailable"), (503, "roster_unavailable"),
    (503, "roster_stale"),
  ] as [(Int, String)?] {
    #expect(
      note(refusal)
        == "The relay admission record \(record) is not published. Send the same record again:\n\(resend)")
  }
  for (status, reason) in [
    (409, "roster_not_current"), (400, "expired"), (409, "admission_conflict"), (409, "stale_admission"),
    (403, "wrong_audience"),
  ] {
    #expect(
      note((status, reason))
        == "The relay admission record \(record) is not published, and sending it again cannot succeed "
        + "(\(reason)). Sign a new one of the newest roster and send it:\n"
        + "cerebryte-dev relay admission sign --dir '/fleet' --send --coordinator 'http://127.0.0.1:9208'")
  }
}

/// Both commands a note gives quote the coordinator's address, so that a shell such as zsh takes an IPv6 one, whose
/// brackets it would otherwise read as a pattern, as written.
@Test(.timeLimit(.minutes(1))) func theCommandsANoteGivesQuoteTheCoordinator() throws {
  let coordinator = try LoopbackCoordinator("http://[::1]:23732")
  #expect(
    coordinator.resendCommand(forRelayAdmissionAt: "/fleet/r.cbo").hasSuffix(
      " --data-binary @'/fleet/r.cbo' 'http://[::1]:23732/relay/admission'"))
  let refused = (409, Data(#"{"reason":"roster_not_current"}"#.utf8))
  #expect(
    coordinator.notPublishedNote(refusal: refused, writtenAt: "/fleet/r.cbo", fleetDirectory: "/fleet")
      .hasSuffix(
        "\ncerebryte-dev relay admission sign --dir '/fleet' --send --coordinator 'http://[::1]:23732'"))
}

/// Once the roster is adopted, a refusal of what follows it, before the record is sent, names the record as not
/// published, with the command that sends it; a refusal of the roster itself names nothing more.
@Test(.timeLimit(.minutes(1))) func aRecordNeverSentAfterAnAdoptedRosterIsNamed() async throws {
  let fleet = try RelayFleet()
  let change = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.directory, id: "mac-b", status: .suspended, at: Fleet.start + 5)
  let statusRecord = try #require(change.relayAdmission)
  let notes = Mutex<[String]>([])
  func noted(_ line: String) { notes.withLock { $0.append(line) } }

  let refusingRoster = try ScriptedCoordinator.at(
    port: 9209, refusing: ["/roster": [(409, "roster_conflict")]])
  await #expect(throws: (any Error).self) {
    try await FleetCommand.SetStatus.publish(
      change, fleetDirectory: fleet.directory, to: refusingRoster, note: noted)
  }
  #expect(notes.withLock { $0 }.isEmpty)

  let refusingCheckpoint = try ScriptedCoordinator.at(
    port: 9210, refusing: ["/roster/checkpoint": [(409, "checkpoint_conflict")]])
  await #expect(throws: (any Error).self) {
    try await FleetCommand.SetStatus.publish(
      change, fleetDirectory: fleet.directory, to: refusingCheckpoint, note: noted)
  }
  #expect(ScriptedCoordinator.seen(port: 9210).map(\.line) == ["PUT /roster", "PUT /roster/checkpoint"])
  #expect(
    notes.withLock { $0 } == [
      refusingCheckpoint.notPublishedNote(
        refusal: nil, writtenAt: statusRecord, fleetDirectory: fleet.directory)
    ])

  notes.withLock { $0 = [] }
  let approved = try enrollNode(
    "mac-f", key: try SoftwareCompositeSigningKey(), fleetDirectory: fleet.directory,
    clock: ManualClock(Fleet.start + 10))
  let approvalRecord = try #require(approved.relayAdmission)
  let response = "/enrollment/requests/\(approved.requestID.uuidString.lowercased())/response"
  let refusingResponse = try ScriptedCoordinator.at(port: 9211, refusing: [response: [(409, "request_gone")]])
  await #expect(throws: (any Error).self) {
    try await EnrollmentCommand.Approve.publish(
      approved, fleetDirectory: fleet.directory, to: refusingResponse, note: noted)
  }
  #expect(
    ScriptedCoordinator.seen(port: 9211).map(\.line) == [
      "PUT /roster", "PUT /roster/checkpoint", "PUT \(response)",
    ])
  #expect(
    notes.withLock { $0 } == [
      refusingResponse.notPublishedNote(
        refusal: nil, writtenAt: approvalRecord, fleetDirectory: fleet.directory)
    ])
}

/// `roster sign` writes a roster naming a relay with its record, issued as it is signed; a roster naming none has
/// none. Either file there already writes nothing.
@Test(.timeLimit(.minutes(1))) func aSignedRosterNamingARelayComesWithItsRecord() throws {
  let fleet = try RelayFleet()
  let record = try #require(fleet.rosterRecord)
  #expect(record == fleet.file("relay-admission-2-\(Fleet.start).cbo"))
  #expect(
    try fleet.verify(try fleet.read(record), at: Fleet.start).identities == [
      try fleet.entry("mac-a", [.route, .push]), try fleet.entry("mac-b", [.route]),
      try fleet.entry("mac-d", [.route]),
    ])
  #expect(try RelayFleet(namingARelay: false).rosterRecord == nil)

  let latest = try DevelopmentFleet.latestRoster(in: fleet.directory)
  var next = latest.document
  next.version = 3
  next.previousHash = latest.contentHash
  try DevelopmentFleet.encoded(next).write(to: URL(fileURLWithPath: fleet.file("roster-3.json")))
  let taken = fleet.file("relay-admission-3-\(Fleet.start + 1).cbo")
  try Data("taken".utf8).write(to: URL(fileURLWithPath: taken))
  #expect(throws: DevelopmentFleetError.exists(taken)) {
    try DevelopmentFleet.signRosterFile(
      fleetDirectory: fleet.directory, document: fleet.file("roster-3.json"),
      previous: fleet.file("roster-2.cbo"), output: fleet.file("roster-3.cbo"), at: Fleet.start + 1)
  }
  #expect(!FileManager.default.fileExists(atPath: fleet.file("roster-3.cbo")))
  #expect(try fleet.read(taken) == Data("taken".utf8))
}

/// An approval into a roster naming a relay writes the roster's record with it, and `--send` publishes it last,
/// after the roster, its checkpoint and the response, each the bytes written; a roster naming none has none.
@Test(.timeLimit(.minutes(1))) func anApprovalIntoARelayRosterPublishesItsRecordLast() async throws {
  let fleet = try RelayFleet()
  let clock = ManualClock(Fleet.start + 10)
  let approved = try enrollNode(
    "mac-f", key: try SoftwareCompositeSigningKey(), fleetDirectory: fleet.directory, clock: clock)
  let record = try #require(approved.relayAdmission)
  #expect(record == fleet.file("relay-admission-3-\(Fleet.start + 10).cbo"))
  let verified = try fleet.verify(try fleet.read(record), at: Fleet.start + 10)
  #expect(verified.rosterVersion == 3)
  #expect(
    verified.identities == [
      try fleet.entry("mac-a", [.route, .push]), try fleet.entry("mac-b", [.route]),
      try fleet.entry("mac-d", [.route]),
    ])
  try await EnrollmentCommand.Approve.publish(
    approved, fleetDirectory: fleet.directory, to: try ScriptedCoordinator.at(port: 9207, refusing: [:]))
  let seen = ScriptedCoordinator.seen(port: 9207)
  #expect(
    seen.map(\.line) == [
      "PUT /roster", "PUT /roster/checkpoint",
      "PUT /enrollment/requests/\(approved.requestID.uuidString.lowercased())/response",
      "PUT /relay/admission",
    ])
  #expect(
    seen.map(\.body) == [
      try fleet.read(approved.roster), try fleet.read(approved.checkpoint), try fleet.read(approved.response),
      try fleet.read(record),
    ])

  let plain = try RelayFleet(namingARelay: false)
  let unrelayed = try enrollNode(
    "mac-f", key: try SoftwareCompositeSigningKey(), fleetDirectory: plain.directory, clock: clock)
  #expect(unrelayed.relayAdmission == nil)
  #expect(try plain.records().isEmpty)
}

/// An approval keeps its record with the rest of what it decided: one stopped before the record is written writes it,
/// as decided, when it is finished. A file in the record's place refuses the approval before anything is kept.
@Test(.timeLimit(.minutes(1))) func anInterruptedApprovalWritesTheRecordItDecided() throws {
  let fleet = try RelayFleet()
  let clock = ManualClock(Fleet.start + 10)
  let taken = fleet.file("relay-admission-3-\(Fleet.start + 10).cbo")
  try Data("taken".utf8).write(to: URL(fileURLWithPath: taken))
  let refused = try pendingDevice("mac-f", in: fleet, clock: clock)
  #expect(throws: DevelopmentFleetError.exists(taken)) {
    try DevelopmentFleet.withAuthority(fleetDirectory: fleet.directory, clock: clock) {
      try DevelopmentFleet.recordApproval($0, requestID: refused.requestID, typedWords: refused.words)
    }
  }
  #expect(!FileManager.default.fileExists(atPath: fleet.file(DevelopmentFleet.approvalFileName)))
  #expect(!FileManager.default.fileExists(atPath: fleet.file("roster-3.cbo")))
  try FileManager.default.removeItem(atPath: taken)

  let decided = try DevelopmentFleet.withAuthority(fleetDirectory: fleet.directory, clock: clock) {
    try DevelopmentFleet.recordApproval($0, requestID: refused.requestID, typedWords: refused.words)
  }
  let record = try #require(decided.relayAdmission)
  #expect(record.issuedAt == Fleet.start + 10)
  let steps = DevelopmentFleet.approvalSteps(decided, in: fleet.directory, resumed: false)
  #expect(steps.count == 7)
  for step in steps.prefix(2) { try step() }
  let finished = try DevelopmentFleet.approve(
    fleetDirectory: fleet.directory, requestID: refused.requestID, typedWords: { throw WordsAsked() },
    clock: clock)
  #expect(finished.resumed)
  #expect(try fleet.read(try #require(finished.relayAdmission)) == record.object)
  _ = try fleet.verify(record.object, at: Fleet.start + 10)
}

private struct WordsAsked: Error {}

/// A request that supersedes a marked node is shown with the marks it will carry, and its approval's record lists the
/// new identity with them in the old one's place. Superseding an unmarked identity carries none (issue #215).
@Test(.timeLimit(.minutes(1))) func aReplacementShowsAndCarriesTheRelayMarks() throws {
  let fleet = try RelayFleet()
  let clock = ManualClock(Fleet.start + 10)
  let grant = EnrollmentGrant(
    kind: .node, id: "mac-f", owner: "operator", deviceClass: "mac", labels: ["macos"],
    bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
    capacityCaps: CapacityCaps(memoryBytes: 32 << 30, cpuMillis: 8_000), supersedes: "mac-a")
  let issued = try DevelopmentFleet.issueToken(
    fleetDirectory: fleet.directory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  let key = try SoftwareCompositeSigningKey()
  let device = try deviceRequest(issued, id: "mac-f", key: key, fleetDirectory: fleet.directory, clock: clock)
  let shown = try #require(
    DevelopmentFleet.receiveRequests(
      fleetDirectory: fleet.directory,
      answer: try JSONSerialization.data(withJSONObject: [
        "requests": [device.pending.envelope.encoded.base64EncodedString()]
      ]), clock: clock
    ).pending.first)
  let head = try DevelopmentFleet.latestRoster(in: fleet.directory).document
  #expect(EnrollmentCommand.Pending.describe(shown, under: head).contains("\n  Relay:        route, push\n"))
  var unrelated = shown.grant
  unrelated.supersedes = "mac-e"
  #expect(unrelated.relayMarks(carriedIn: head) == nil)

  let approved = try DevelopmentFleet.approve(
    fleetDirectory: fleet.directory, requestID: device.pending.requestID,
    typedWords: { device.pending.fingerprint.typedWords.joined(separator: " ") }, clock: clock)
  #expect(approved.relay == [.route, .push])
  #expect(EnrollmentCommand.Approve.describe(approved).contains("\nRelay:      route, push\n"))
  let verified = try fleet.verify(try fleet.read(try #require(approved.relayAdmission)), at: Fleet.start + 10)
  #expect(
    verified.identities == [
      try fleet.entry("mac-b", [.route]), try fleet.entry("mac-d", [.route]),
      RelayAdmission.Entry(id: "mac-f", identityKey: key.publicKey.rawRepresentation, uses: [.route, .push]),
    ])
}

/// A token whose grant cannot hold the relay marks of the identity it supersedes is refused as `invalid_grant`, and
/// the refusal names the marks it cannot hold; nothing is issued (issue #215).
@Test(.timeLimit(.minutes(1))) func aTokenThatWouldDropARelayMarkNamesTheMarks() throws {
  let fleet = try RelayFleet()
  let clock = ManualClock(Fleet.start + 10)
  var grant = EnrollmentGrant(
    kind: .node, id: "mac-f", owner: "operator", deviceClass: "mac", labels: ["macos"],
    bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
    capacityCaps: CapacityCaps(memoryBytes: 32 << 30, cpuMillis: 8_000), vaultNode: true, supersedes: "mac-a")
  let refusal = DevelopmentFleetError.relayMarksNotHeld(superseded: "mac-a", marks: ["route"])
  #expect(throws: refusal) {
    try DevelopmentFleet.issueToken(
      fleetDirectory: fleet.directory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  }
  #expect(
    refusal.description.hasPrefix(
      "the authority refused it (invalid_grant): mac-a carries the relay marks route, which this grant"))
  #expect(
    try FileManager.default.contentsOfDirectory(atPath: fleet.directory).allSatisfy {
      !$0.hasPrefix("enrollment-token-")
    })
  grant.supersedes = "mac-e"
  grant.bindings = [RoleBinding(role: "no-such-role", scope: nil, expires: nil)]
  #expect(throws: DevelopmentFleetError.authorityRefused("invalid_grant")) {
    try DevelopmentFleet.issueToken(
      fleetDirectory: fleet.directory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  }
}

/// A node's request under a new token, taken in by the authority of `fleet` and pending: its id and the words that
/// approve it.
private func pendingDevice(
  _ id: String, in fleet: RelayFleet, clock: ManualClock
) throws -> (requestID: UUID, words: String) {
  let grant = EnrollmentGrant(
    kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: ["macos"],
    bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
    capacityCaps: CapacityCaps(memoryBytes: 32 << 30, cpuMillis: 8_000))
  let issued = try DevelopmentFleet.issueToken(
    fleetDirectory: fleet.directory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  let device = try deviceRequest(
    issued, id: id, key: try SoftwareCompositeSigningKey(), fleetDirectory: fleet.directory, clock: clock)
  _ = try DevelopmentFleet.receiveRequests(
    fleetDirectory: fleet.directory,
    answer: try JSONSerialization.data(withJSONObject: [
      "requests": [device.pending.envelope.encoded.base64EncodedString()]
    ]), clock: clock)
  return (device.pending.requestID, device.pending.fingerprint.typedWords.joined(separator: " "))
}

/// A coordinator stub for one test, told apart by the port in its address: it answers each path's scripted refusals
/// first, with `Retry-After` 1 and the reason, then 200 with a body like the coordinator's state, and notes each
/// request's method, path and body. A request that is not a signed object fails.
private final class ScriptedCoordinator: URLProtocol, @unchecked Sendable {
  struct Request {
    let line: String
    let body: Data
  }

  private struct Script {
    var refusals: [String: [(status: Int, reason: String)]]
    var seen: [Request] = []
  }

  private static let scripts = Mutex<[Int: Script]>([:])

  static func at(
    port: Int, refusing refusals: [String: [(status: Int, reason: String)]]
  ) throws -> LoopbackCoordinator {
    scripts.withLock { $0[port] = Script(refusals: refusals) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ScriptedCoordinator.self]
    return try LoopbackCoordinator("http://127.0.0.1:\(port)", configuration: configuration)
  }

  static func seen(port: Int) -> [Request] { scripts.withLock { $0[port]?.seen ?? [] } }

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let port = url.port,
      request.value(forHTTPHeaderField: "Content-Type") == LoopbackCoordinator.signedObjectMediaType
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let line = "\(request.httpMethod ?? "none") \(url.path)"
    let body = Self.body(of: request)
    let refusal = Self.scripts.withLock { scripts -> (status: Int, reason: String)? in
      scripts[port]?.seen.append(Request(line: line, body: body))
      guard let next = scripts[port]?.refusals[url.path]?.first else { return nil }
      scripts[port]?.refusals[url.path]?.removeFirst()
      return next
    }
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: refusal?.status ?? 200, httpVersion: "HTTP/1.1",
        headerFields: refusal == nil ? [:] : ["Retry-After": "1"])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    let answer = refusal.map { #"{"reason":"\#($0.reason)"}"# } ?? #"{"relay_id":"\#(relayID)"}"#
    client?.urlProtocol(self, didLoad: Data(answer.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  /// The body sent, which reaches a protocol as a stream.
  private static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
      data.append(buffer, count: read)
    }
    return data
  }
}

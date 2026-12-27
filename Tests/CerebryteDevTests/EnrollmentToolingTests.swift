import CerebryteEnrollment
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import cerebryte_dev

private let gib: Int64 = 1 << 30

/// A development fleet from `fleet init`, whose first roster holds the built-in roles, and devices enrolling into it.
private struct Authority {
  let root: TemporaryDirectory
  let coordinator: TemporaryDirectory
  let fleetDirectory: String
  let clock = ManualClock(Fleet.start)

  init() throws {
    root = try TemporaryDirectory()
    coordinator = try TemporaryDirectory()
    fleetDirectory = root.file("fleet")
    _ = try DevelopmentFleet.initialize(
      fleetDirectory: fleetDirectory, coordinatorStateDirectory: coordinator.path, at: Fleet.start)
  }

  func read(_ path: String) throws -> Data { try Data(contentsOf: URL(fileURLWithPath: path)) }

  func file(_ name: String) -> String { "\(fleetDirectory)/\(name)" }

  static func grant(_ id: String = Fleet.mac) -> EnrollmentGrant {
    EnrollmentGrant(
      kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: ["macos"],
      bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)],
      capacityCaps: CapacityCaps(memoryBytes: 32 * gib, cpuMillis: 8_000))
  }

  func issue(_ id: String = Fleet.mac) throws -> DevelopmentFleet.IssuedToken {
    try DevelopmentFleet.issueToken(
      fleetDirectory: fleetDirectory, grant: Self.grant(id), addressHint: "http://127.0.0.1:23732",
      clock: clock)
  }

  /// A device's request under `issued`, prepared as a worker prepares it, with the reply key it holds.
  func device(
    _ issued: DevelopmentFleet.IssuedToken, id: String = Fleet.mac
  ) throws -> (pending: PendingEnrollment, replyKey: PrekeyPrivateKey) {
    try deviceRequest(
      issued, id: id, key: try SoftwareCompositeSigningKey(), fleetDirectory: fleetDirectory, clock: clock)
  }

  /// The answer a coordinator gives `POST /enrollment/requests/pending` holding `envelopes`.
  static func answer(_ envelopes: [Data]) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["requests": envelopes.map { $0.base64EncodedString() }])
  }

  func receive(
    _ envelopes: [Data], maximumRefusals: Int = EnrollmentAuthority.defaultMaximumRefusals
  ) throws -> (refused: [DevelopmentFleet.RefusedRequest], droppedRefusals: Int, pending: [PendingApproval]) {
    try DevelopmentFleet.receiveRequests(
      fleetDirectory: fleetDirectory, answer: try Self.answer(envelopes), maximumRefusals: maximumRefusals,
      clock: clock)
  }

  /// Makes every store of the ledger fail until the returned closure is called: the store writes its new contents
  /// beside the ledger first, and a directory there cannot be replaced.
  func blockingLedgerStores() throws -> () throws -> Void {
    let aside = file("\(DevelopmentFleet.ledgerFileName).new")
    try FileManager.default.createDirectory(atPath: aside, withIntermediateDirectories: false)
    return { try FileManager.default.removeItem(atPath: aside) }
  }

  /// The ids of the prekeys the stored ledger notes as published.
  func storedPublishedPrekeys() throws -> [String] {
    let ledger = try JSONSerialization.jsonObject(with: read(file(DevelopmentFleet.ledgerFileName)))
    let published = try #require((ledger as? [String: Any])?["published_prekeys"] as? [[String: Any]])
    return published.compactMap { ($0["id"] as? String)?.lowercased() }
  }

  /// How many refusals the stored ledger keeps.
  func storedRefusals() throws -> Int {
    let ledger = try JSONSerialization.jsonObject(with: read(file(DevelopmentFleet.ledgerFileName)))
    return try #require((ledger as? [String: Any])?["refusals"] as? [Any]).count
  }

  func approve(_ pending: PendingEnrollment, typing typed: String? = nil) throws -> DevelopmentFleet.Approved
  {
    try DevelopmentFleet.approve(
      fleetDirectory: fleetDirectory, requestID: pending.requestID,
      typedWords: { typed ?? pending.fingerprint.typedWords.joined(separator: " ") }, clock: clock)
  }

  /// Every file under the fleet directory, by path.
  func everyFile() throws -> [(path: String, contents: Data)] {
    let names = try FileManager.default.subpathsOfDirectory(atPath: fleetDirectory)
    return try names.compactMap { name in
      let path = file(name)
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue
      else { return nil }
      return (path, try read(path))
    }
  }

  func mode(_ path: String) throws -> Int {
    try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
  }

  func recordLines() throws -> [[String: String]] {
    try String(decoding: read(file(DevelopmentFleet.recordFileName)), as: UTF8.self)
      .split(separator: "\n").map { try JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
  }
}

/// What `enrollment token` with `arguments`, which give `--id`, issues its token for.
private func granted(_ arguments: [String]) throws -> EnrollmentGrant {
  let token = try EnrollmentCommand.Token.parse(arguments)
  return token.grant(id: try #require(token.id))
}

/// A token's bundle is shown and never written; its announcement and the prekey it is sealed to are, and what the
/// authority keeps is owner-only.
@Test(.timeLimit(.minutes(1))) func aTokenIsIssuedWithItsAnnouncementAndAPrekey() throws {
  let fleet = try Authority()
  let issued = try fleet.issue()
  let announced = try SignedObject(parsing: fleet.read(issued.announcement))
  #expect(announced.header.objectType == .enrollmentToken && announced.header.signer == .developmentKey)
  #expect(
    issued.announcement
      == fleet.file("enrollment-token-\(issued.bundle.token.id.uuidString.lowercased()).cbo"))
  #expect(issued.prekey.isNew)
  #expect(try fleet.read(issued.prekey.path) == issued.prekey.object)
  #expect(try SignedObject(parsing: issued.prekey.object).header.objectType == .enrollmentPrekey)
  #expect(try EnrollmentBundle(parsing: issued.bundle.line).token.id == issued.bundle.token.id)

  for (path, contents) in try fleet.everyFile() {
    #expect(contents.range(of: Data(issued.bundle.line.utf8)) == nil, "\(path) holds the bundle")
  }
  #expect(try fleet.mode(fleet.file(DevelopmentFleet.ledgerFileName)) == 0o600)
  #expect(try fleet.mode(fleet.file(DevelopmentFleet.recordFileName)) == 0o600)
  #expect(try fleet.mode(fleet.file(DevelopmentFleet.prekeyDirectoryName)) == 0o700)
  #expect(try fleet.mode(issued.prekey.path.replacingOccurrences(of: ".cbo", with: ".key")) == 0o600)
  #expect(try fleet.recordLines().map { $0["event"] } == ["prekey_published", "token_issued"])
}

/// One prekey serves every token until it has less than a day left; then a new one is published, and one past its
/// expiry is deleted with its private half.
@Test(.timeLimit(.minutes(1))) func thePrekeyIsRenewedBeforeItRunsOut() throws {
  let fleet = try Authority()
  let first = try fleet.issue()
  let second = try fleet.issue("mac-2")
  #expect(
    !second.prekey.isNew
      && second.prekey
        == DevelopmentFleet.AuthorityPrekeyFile(
          path: first.prekey.path, object: first.prekey.object, isNew: false)
  )
  fleet.clock.advance(by: TimeInterval(AuthorityPrekey.maximumLifetime - DevelopmentFleet.prekeyRenewal))
  let renewed = try fleet.issue("mac-3")
  #expect(renewed.prekey.isNew && renewed.prekey.path != first.prekey.path)
  #expect(FileManager.default.fileExists(atPath: first.prekey.path))
  fleet.clock.advance(by: TimeInterval(DevelopmentFleet.prekeyRenewal + 1))
  let held = try DevelopmentFleet.ensurePrekey(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock)
  #expect(held.path != first.prekey.path)
  #expect(FileManager.default.fileExists(atPath: renewed.prekey.path))
  #expect(!FileManager.default.fileExists(atPath: first.prekey.path))
  #expect(
    !FileManager.default.fileExists(atPath: first.prekey.path.replacingOccurrences(of: ".cbo", with: ".key")))
}

/// A request is taken in, shown with the first six words the device shows, refused on wrong words with nothing
/// written but the count, and approved on the right ones into a roster, a checkpoint and a response the device
/// adopts. No word reaches any file.
@Test(.timeLimit(.minutes(1))) func aRequestIsTakenInAndApproved() throws {
  let fleet = try Authority()
  let issued = try fleet.issue()
  let device = try fleet.device(issued)
  let received = try fleet.receive([device.pending.envelope.encoded])
  #expect(received.refused.isEmpty)
  let shown = try #require(received.pending.first)
  #expect(received.pending.count == 1 && shown.requestID == device.pending.requestID)
  #expect(shown.fingerprint.words == Array(device.pending.fingerprint.words.prefix(6)))
  #expect(shown.ceilingApplies)
  let head = try DevelopmentFleet.latestRoster(in: fleet.fleetDirectory).document
  #expect(
    EnrollmentCommand.Pending.describe(shown, under: head).contains(
      shown.fingerprint.groups.map { $0.joined(separator: " ") }.joined(separator: "  ")))

  let wrong = device.pending.fingerprint.words.prefix(6).joined(separator: " ")
  #expect(throws: DevelopmentFleetError.authorityRefused("fingerprint_mismatch")) {
    try fleet.approve(device.pending, typing: wrong)
  }
  #expect(!FileManager.default.fileExists(atPath: fleet.file("roster-2.cbo")))
  #expect(
    try DevelopmentFleet.pendingApprovals(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock).count == 1
  )

  let approved = try fleet.approve(device.pending)
  #expect(approved.rosterVersion == 2 && approved.roster == fleet.file("roster-2.cbo"))
  let opened = try device.pending.open(
    try fleet.read(approved.response), replyKey: device.replyKey, clock: fleet.clock)
  #expect(opened.rosterVersion == 2)
  let chain = try (1...2).map { try fleet.read(fleet.file("roster-\($0).cbo")) }
  let adoption = try opened.adopt(chain: chain, clock: fleet.clock)
  #expect(adoption.rosters.last?.document.identities.last?.id == Fleet.mac)
  let checkpoint = try SignedObject(parsing: fleet.read(approved.checkpoint))
  #expect(checkpoint.header.objectType == .rosterCheckpoint && checkpoint.header.rosterVersion == 2)
  #expect(
    try DevelopmentFleet.pendingApprovals(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock).isEmpty)

  let words = device.pending.fingerprint.words
  for (path, contents) in try fleet.everyFile() {
    for phrase in [words.prefix(6), words.suffix(6), words.prefix(3), words.suffix(3)] {
      #expect(contents.range(of: Data(phrase.joined(separator: " ").utf8)) == nil, "\(path) holds words")
    }
  }
  #expect(
    try fleet.recordLines().map { $0["event"] } == [
      "prekey_published", "token_issued", "request_received", "approval_refused", "request_approved",
    ])
  #expect(try fleet.recordLines()[3]["reason"] == "fingerprint_mismatch")
}

/// A request the ledger holds is not taken in again, as the coordinator keeps offering it until its response is
/// stored; what cannot be taken in is refused and recorded, and an answer of another shape is refused whole.
@Test(.timeLimit(.minutes(1))) func requestsAreTakenInOnce() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  let envelope = device.pending.envelope.encoded
  _ = try fleet.receive([envelope])
  let again = try fleet.receive([envelope])
  #expect(again.refused.isEmpty && again.pending.map(\.requestID) == [device.pending.requestID])

  let stranger = try fleet.device(try fleet.issue("mac-2"))
  var tampered = stranger.pending.envelope.encoded
  tampered[tampered.count - 1] ^= 1
  let refused = try fleet.receive([tampered, Data("garbage".utf8)])
  #expect(refused.refused.map(\.requestID) == [stranger.pending.requestID, nil])
  #expect(refused.pending.map(\.requestID) == [device.pending.requestID])
  #expect(try fleet.recordLines().filter { $0["event"] == "request_refused" }.count == 2)
  #expect(throws: DevelopmentFleetError.malformedPendingReply) {
    try DevelopmentFleet.receiveRequests(
      fleetDirectory: fleet.fleetDirectory, answer: Data(#"{"requests":[1]}"#.utf8), clock: fleet.clock)
  }
}

/// A refused request is refused once: two `pending --send` runs offered the same refused requests, one made for a
/// mistyped id and one that does not parse, record and show one refusal for each. The ledger stored after their
/// token's lifetime and the clock tolerance keeps neither.
@Test(.timeLimit(.minutes(1))) func aRefusedRequestIsRefusedAndRecordedOnce() throws {
  let fleet = try Authority()
  let mistyped = try fleet.device(try fleet.issue(), id: "mac-2")
  let offered = [mistyped.pending.envelope.encoded, Data("garbage".utf8)]
  let first = try fleet.receive(offered)
  #expect(first.refused.map(\.requestID) == [mistyped.pending.requestID, nil])
  #expect(first.refused.first?.reason == "payload_unseal_failed" && first.droppedRefusals == 0)
  let second = try fleet.receive(offered)
  #expect(second.refused.isEmpty && second.pending.isEmpty && second.droppedRefusals == 0)
  let refusals = try fleet.recordLines().filter { $0["event"] == "request_refused" }
  #expect(refusals.map { $0["request_id"] } == [mistyped.pending.requestID.uuidString.lowercased(), "none"])
  #expect(try fleet.storedRefusals() == 2)

  fleet.clock.advance(by: TimeInterval(EnrollmentToken.lifetime + SignedObjectVerifier.clockTolerance + 1))
  _ = try fleet.issue("mac-3")
  #expect(try fleet.storedRefusals() == 0)
}

/// Only the envelope refused is skipped: another envelope under the same request id, such as junk sent first by
/// someone who learned it, hides nothing, and the device's own request is taken in at the next run.
@Test(.timeLimit(.minutes(1))) func junkUnderARequestIDDoesNotHideTheRequest() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  var junk = device.pending.envelope.encoded
  junk[junk.count - 1] ^= 1
  #expect(try fleet.receive([junk]).refused.map(\.requestID) == [device.pending.requestID])
  let next = try fleet.receive([junk, device.pending.envelope.encoded])
  #expect(next.refused.isEmpty && next.pending.map(\.requestID) == [device.pending.requestID])
  #expect(try fleet.recordLines().filter { $0["event"] == "request_refused" }.count == 1)
}

/// A request refused because the authority's prekey was missing keeps no refusal: once the prekey is back, a later
/// run takes the request in.
@Test(.timeLimit(.minutes(1))) func aRequestRefusedForAMissingPrekeyIsTakenInOnceItIsBack() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  let prekeys = fleet.file(DevelopmentFleet.prekeyDirectoryName)
  let aside = fleet.root.file("prekeys-aside")
  try FileManager.default.moveItem(atPath: prekeys, toPath: aside)
  let refused = try fleet.receive([device.pending.envelope.encoded])
  #expect(refused.refused.map(\.reason) == ["prekey_not_held"])
  #expect(try fleet.storedRefusals() == 0)
  try FileManager.default.removeItem(atPath: prekeys)
  try FileManager.default.moveItem(atPath: aside, toPath: prekeys)
  let received = try fleet.receive([device.pending.envelope.encoded])
  #expect(received.refused.isEmpty && received.pending.map(\.requestID) == [device.pending.requestID])
}

/// A request whose box names a prekey id this authority never published, such as one patched by anyone who saw it,
/// is refused as a prekey not held, and recorded once however many runs it is offered to.
@Test(.timeLimit(.minutes(1))) func aRequestNamingAnUnpublishedPrekeyIsRecordedOnce() throws {
  let fleet = try Authority()
  let issued = try fleet.issue()
  let device = try fleet.device(issued)
  let prekeyID = try SignedObject(parsing: issued.prekey.object).header.uniqueID
  var patched = device.pending.envelope.encoded
  let at = try #require(patched.firstRange(of: withUnsafeBytes(of: prekeyID.uuid) { Data($0) })).lowerBound
  patched[at] ^= 1
  #expect(try fleet.receive([patched]).refused.map(\.reason) == ["prekey_not_held"])
  #expect(try fleet.receive([patched]).refused.isEmpty)
  #expect(try fleet.recordLines().filter { $0["event"] == "request_refused" }.count == 1)
  #expect(try fleet.storedRefusals() == 1)
}

/// Past the maximum, the oldest refusals are dropped from the ledger, and the record says how many, once a run.
@Test(.timeLimit(.minutes(1))) func refusalsPastTheMaximumAreDroppedAndRecorded() throws {
  let fleet = try Authority()
  let maximum = EnrollmentAuthority.maximumRefusalsRange.lowerBound
  let offered = (0...maximum + 1).map { Data("garbage \($0)".utf8) }
  let received = try fleet.receive(offered, maximumRefusals: maximum)
  #expect(received.refused.count == maximum + 2 && received.droppedRefusals == 2)
  #expect(try fleet.storedRefusals() == maximum)
  // Each refusal that drops older ones is followed by a line saying how many, written before the ledger without them.
  let tail = try fleet.recordLines().suffix(4).map { [$0["event"], $0["count"]] }
  #expect(
    tail == [
      ["request_refused", nil], ["refusals_dropped", "1"], ["request_refused", nil],
      ["refusals_dropped", "1"],
    ])
  #expect(
    try fleet.recordLines().filter { $0["event"] == "refusals_dropped" }.allSatisfy {
      $0["maximum"] == "\(maximum)"
    })
  #expect(try fleet.receive(Array(offered.suffix(maximum)), maximumRefusals: maximum).refused.isEmpty)
  #expect(try fleet.recordLines().filter { $0["event"] == "refusals_dropped" }.count == 2)

  // A drop is recorded even when the ledger that leaves it out is never stored.
  let unblock = try fleet.blockingLedgerStores()
  #expect(throws: (any Error).self) {
    try fleet.receive([Data("garbage past".utf8)], maximumRefusals: maximum)
  }
  try unblock()
  #expect(try fleet.recordLines().filter { $0["event"] == "refusals_dropped" }.count == 3)
}

/// A run records each outcome before it stores the ledger that keeps it: a run whose store fails after a refusal has
/// recorded it, and the next run, given the ledger as it was, refuses and records the request again.
@Test(.timeLimit(.minutes(1))) func aRefusalIsRecordedBeforeTheLedgerIsStored() throws {
  let fleet = try Authority()
  let mistyped = try fleet.device(try fleet.issue(), id: "mac-2")
  let refusals = { try fleet.recordLines().filter { $0["event"] == "request_refused" }.count }
  let unblock = try fleet.blockingLedgerStores()
  #expect(throws: (any Error).self) { try fleet.receive([mistyped.pending.envelope.encoded]) }
  try unblock()
  #expect(try refusals() == 1 && fleet.storedRefusals() == 0)
  #expect(try fleet.receive([mistyped.pending.envelope.encoded]).refused.count == 1)
  #expect(try refusals() == 2 && fleet.storedRefusals() == 1)
}

/// A prekey is noted as published in the stored ledger before its files are written, whether the command that made it
/// went on or not: `enrollment prekey`, and `enrollment token` refused after it published one.
@Test(.timeLimit(.minutes(1))) func aPrekeyIsNotedAsPublishedBeforeItsFilesAreWritten() throws {
  let fleet = try Authority()
  let prekey = try DevelopmentFleet.ensurePrekey(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock)
  let first = try SignedObject(parsing: prekey.object).header.uniqueID.uuidString.lowercased()
  #expect(prekey.isNew)
  #expect(try fleet.storedPublishedPrekeys() == [first])

  let other = try Authority()
  #expect(throws: DevelopmentFleetError.authorityRefused("reserved_name")) {
    try DevelopmentFleet.issueToken(
      fleetDirectory: other.fleetDirectory, grant: Authority.grant("other"),
      addressHint: "http://127.0.0.1:23732",
      clock: other.clock)
  }
  let directory = other.file(DevelopmentFleet.prekeyDirectoryName)
  let written = try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasSuffix(".cbo") }
    .map {
      try SignedObject(parsing: other.read("\(directory)/\($0)")).header.uniqueID.uuidString.lowercased()
    }
  #expect(written.count == 1)
  #expect(try other.storedPublishedPrekeys() == written)
}

/// After an upgrade from a ledger that noted no prekey as published, an authority holding no prekey at all, its
/// `enrollment-prekeys/` missing, keeps no refusal of a request sealed to one: it opens no request, so the refusal is
/// its own. Once the prekeys are back, the next run takes the request in.
@Test(.timeLimit(.minutes(1))) func anUpgradedAuthorityWithItsPrekeysMissingKeepsNoRefusal() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  let ledger = fleet.file(DevelopmentFleet.ledgerFileName)
  var earlier = try #require(try JSONSerialization.jsonObject(with: fleet.read(ledger)) as? [String: Any])
  earlier["version"] = 1
  earlier["refusals"] = nil
  earlier["published_prekeys"] = nil
  try JSONSerialization.data(withJSONObject: earlier).write(to: URL(fileURLWithPath: ledger))
  let prekeys = fleet.file(DevelopmentFleet.prekeyDirectoryName)
  let aside = fleet.root.file("prekeys-aside")
  try FileManager.default.moveItem(atPath: prekeys, toPath: aside)

  #expect(try fleet.receive([device.pending.envelope.encoded]).refused.map(\.reason) == ["prekey_not_held"])
  #expect(try fleet.storedRefusals() == 0)
  try FileManager.default.removeItem(atPath: prekeys)
  try FileManager.default.moveItem(atPath: aside, toPath: prekeys)
  let received = try fleet.receive([device.pending.envelope.encoded])
  #expect(received.refused.isEmpty && received.pending.map(\.requestID) == [device.pending.requestID])
}

/// `enrollment pending` keeps at most `--refusals-max` refusals, from 16 to 16,384, and 1,024 by default.
@Test(.timeLimit(.minutes(1))) func pendingTakesTheMaximumOfRefusals() throws {
  let fleet = ["--dir", "/fleet"]
  let standard = try EnrollmentCommand.Pending.parse(fleet)
  #expect(standard.refusalsMax == EnrollmentAuthority.defaultMaximumRefusals)
  #expect(try EnrollmentCommand.Pending.parse(fleet + ["--refusals-max", "16384"]).refusalsMax == 16_384)
  for value in ["15", "16385"] {
    #expect(throws: (any Error).self) {
      try EnrollmentCommand.Pending.parse(fleet + ["--refusals-max", value])
    }
  }
}

/// A denied request leaves the list and cannot be approved; nor can a request never taken in.
@Test(.timeLimit(.minutes(1))) func aDeniedRequestIsNotApproved() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  _ = try fleet.receive([device.pending.envelope.encoded])
  try DevelopmentFleet.deny(
    fleetDirectory: fleet.fleetDirectory, requestID: device.pending.requestID, clock: fleet.clock)
  #expect(
    try DevelopmentFleet.pendingApprovals(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock).isEmpty)
  let id = device.pending.requestID.uuidString.lowercased()
  #expect(throws: DevelopmentFleetError.notPending(id)) { try fleet.approve(device.pending) }
  #expect(throws: DevelopmentFleetError.authorityRefused("request_not_pending")) {
    try DevelopmentFleet.deny(
      fleetDirectory: fleet.fleetDirectory, requestID: device.pending.requestID, clock: fleet.clock)
  }
  #expect(try fleet.recordLines().last?["event"] == "request_denied")
}

/// Approval refuses to replace any file it would write, before it approves: the request stays pending.
@Test(.timeLimit(.minutes(1))) func approvalReplacesNoFile() throws {
  let fleet = try Authority()
  let device = try fleet.device(try fleet.issue())
  _ = try fleet.receive([device.pending.envelope.encoded])
  let response = fleet.file("enrollment-response-\(device.pending.requestID.uuidString.lowercased()).cbo")
  try Data().write(to: URL(fileURLWithPath: response))
  #expect(throws: DevelopmentFleetError.exists(response)) { try fleet.approve(device.pending) }
  #expect(!FileManager.default.fileExists(atPath: fleet.file("roster-2.cbo")))
  try FileManager.default.removeItem(atPath: response)
  #expect(try fleet.approve(device.pending).rosterVersion == 2)
}

/// An approval stopped at any point after it was decided is finished, as decided, by running `approve` for the same
/// request again, without the words; every other command refuses until then, naming it. What it wrote before the stop
/// is kept, never written twice, and the device adopts the response.
@Test(.timeLimit(.minutes(1))) func anInterruptedApprovalIsFinishedByApprovingAgain() throws {
  let stepCount = 6
  for stop in 0..<stepCount {
    let fleet = try Authority()
    let device = try fleet.device(try fleet.issue())
    _ = try fleet.receive([device.pending.envelope.encoded])
    let id = device.pending.requestID.uuidString.lowercased()
    let decided = try DevelopmentFleet.withAuthority(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock)
    {
      try DevelopmentFleet.recordApproval(
        $0, requestID: device.pending.requestID,
        typedWords: device.pending.fingerprint.typedWords.joined(separator: " "))
    }
    let steps = DevelopmentFleet.approvalSteps(decided, in: fleet.fleetDirectory, resumed: false)
    #expect(steps.count == stepCount)
    for step in steps.prefix(stop) { try step() }

    #expect(throws: DevelopmentFleetError.approvalUnfinished(id)) { try fleet.issue("mac-2") }
    #expect(throws: DevelopmentFleetError.approvalUnfinished(id)) {
      try DevelopmentFleet.setStatus(
        fleetDirectory: fleet.fleetDirectory, id: "vault-1", status: .suspended,
        at: Fleet.start)
    }
    #expect(throws: DevelopmentFleetError.approvalUnfinished(id)) {
      try DevelopmentFleet.approve(
        fleetDirectory: fleet.fleetDirectory, requestID: UUID(), typedWords: { "" }, clock: fleet.clock)
    }

    let finished = try DevelopmentFleet.approve(
      fleetDirectory: fleet.fleetDirectory, requestID: device.pending.requestID,
      typedWords: { throw WordsAsked() }, clock: fleet.clock)
    #expect(finished.rosterVersion == 2 && finished.resumed)
    #expect(try fleet.read(finished.roster) == decided.roster)
    #expect(try fleet.read(finished.response) == decided.response)
    #expect(!FileManager.default.fileExists(atPath: fleet.file(DevelopmentFleet.approvalFileName)))
    let opened = try device.pending.open(
      try fleet.read(finished.response), replyKey: device.replyKey, clock: fleet.clock)
    _ = try opened.adopt(
      chain: [try fleet.read(fleet.file("roster-1.cbo")), try fleet.read(finished.roster)], clock: fleet.clock
    )
    #expect(
      try DevelopmentFleet.pendingApprovals(fleetDirectory: fleet.fleetDirectory, clock: fleet.clock).isEmpty)
    #expect(throws: DevelopmentFleetError.notPending(id)) { try fleet.approve(device.pending) }
    let approvals = try fleet.recordLines().filter { $0["event"] == "request_approved" }
    #expect(approvals.count == (stop == stepCount - 1 ? 2 : 1))
    #expect(approvals.last?["resumed"] == "true")
    _ = try fleet.issue("mac-3")
  }
}

private struct WordsAsked: Error {}

/// `roster sign` writes the next roster as approval and `fleet set-status` do, so it takes their lock.
@Test(.timeLimit(.minutes(1))) func rosterSigningTakesTheEnrollmentLock() throws {
  let fleet = try Authority()
  let document = fleet.file("roster-1.json")
  let output = fleet.root.file("signed.cbo")
  let lockPath = fleet.file(DevelopmentFleet.lockFileName)
  let other = try #require(AnotherRun(holding: lockPath))
  #expect(throws: DevelopmentFleetError.enrollmentBusy(lockPath)) {
    try DevelopmentFleet.signRosterFile(
      fleetDirectory: fleet.fleetDirectory, document: document, previous: nil, output: output, at: Fleet.start
    )
  }
  other.stop()
  try DevelopmentFleet.signRosterFile(
    fleetDirectory: fleet.fleetDirectory, document: document, previous: nil, output: output, at: Fleet.start)
  #expect(FileManager.default.fileExists(atPath: output))
}

/// A process forking while a command holds the lock, such as a test spawning one, has a copy of every descriptor
/// until it executes, and a lock tied to a descriptor stays held for as long as that copy lives. The lock is the
/// command's own, so a copy does not keep it.
@Test(.timeLimit(.minutes(1))) func aForkedCopyOfTheCommandDoesNotKeepTheLock() throws {
  let fleet = try Authority()
  let copy = try DevelopmentFleet.withEnrollmentLock(fleetDirectory: fleet.fleetDirectory) {
    try #require(forkedProcessThatWaits())
  }
  defer {
    kill(copy, SIGKILL)
    waitpid(copy, nil, 0)
  }
  _ = try fleet.issue()
}

/// The pid of a copy of this process that waits for a signal, and ends by itself after half a minute.
private func forkedProcessThatWaits() -> pid_t? {
  let pid = forkProcess()
  if pid == 0 {
    alarm(30)
    pause()
    _exit(0)
  }
  return pid > 0 ? pid : nil
}

private func forkProcess() -> pid_t {
  typealias Fork = @convention(c) () -> pid_t
  guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "fork") else { return -1 }
  return unsafeBitCast(symbol, to: Fork.self)()
}

/// Another run of the tool holding the enrollment lock at `path`: a process of its own, as one is, that takes the
/// lock as the tool does and keeps it until it is stopped, or for half a minute.
private struct AnotherRun {
  let pid: pid_t

  init?(holding path: String) {
    var pipeEnds: [Int32] = [0, 0]
    guard pipe(&pipeEnds) == 0, let path = strdup(path) else { return nil }
    defer {
      free(path)
      close(pipeEnds[0])
      close(pipeEnds[1])
    }
    let child = forkProcess()
    if child == 0 {
      alarm(30)
      let descriptor = open(path, O_RDWR | O_CREAT, 0o600)
      var whole = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
      var held: UInt8 = fcntl(descriptor, F_SETLK, &whole) == 0 ? 1 : 0
      _ = write(pipeEnds[1], &held, 1)
      pause()
      _exit(0)
    }
    var answer: UInt8 = 0
    guard child > 0, read(pipeEnds[0], &answer, 1) == 1, answer == 1 else {
      if child > 0 { Self.stop(child) }
      return nil
    }
    pid = child
  }

  func stop() { Self.stop(pid) }

  private static func stop(_ pid: pid_t) {
    kill(pid, SIGKILL)
    waitpid(pid, nil, 0)
  }
}

/// One ledger has one writer: a second command waits for none and changes nothing. A ledger another version wrote,
/// or one others may read, is refused; one stored before refusals were kept is taken up.
@Test(.timeLimit(.minutes(1))) func theLedgerHasOneWriterAndIsOwnerOnly() throws {
  let fleet = try Authority()
  _ = try fleet.issue()
  let lockPath = fleet.file(DevelopmentFleet.lockFileName)
  let other = try #require(AnotherRun(holding: lockPath))
  #expect(throws: DevelopmentFleetError.enrollmentBusy(lockPath)) { try fleet.issue("mac-2") }
  other.stop()
  _ = try fleet.issue("mac-2")

  let ledger = fleet.file(DevelopmentFleet.ledgerFileName)
  let stored = try fleet.read(ledger)
  #expect(chmod(ledger, 0o640) == 0)
  #expect(throws: StorageError.self) { try fleet.issue("mac-3") }
  #expect(chmod(ledger, 0o600) == 0)
  let otherVersion = String(decoding: stored, as: UTF8.self).replacingOccurrences(
    of: #""version":2"#, with: #""version":3"#)
  try Data(otherVersion.utf8).write(to: URL(fileURLWithPath: ledger))
  #expect(throws: DevelopmentFleetError.malformedLedger(ledger)) { try fleet.issue("mac-3") }

  // A ledger stored before refusals and published prekeys were kept is taken up, and stored again in the current
  // form.
  var earlier = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
  #expect(earlier["version"] as? Int == 2)
  earlier["version"] = 1
  earlier["refusals"] = nil
  earlier["published_prekeys"] = nil
  try JSONSerialization.data(withJSONObject: earlier).write(to: URL(fileURLWithPath: ledger))
  _ = try fleet.issue("mac-3")
  #expect(try fleet.storedRefusals() == 0)
}

/// `--send` publishes with PUT where the operation is a PUT, a signed object either way.
@Test(.timeLimit(.minutes(1))) func objectsArePutWhereTheOperationIsAPut() async throws {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [RecordingReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let answer = try await coordinator.send(Data("object".utf8), to: "/enrollment/authority", method: "PUT")
  _ = try await coordinator.send(Data("object".utf8), to: "/enrollment/requests/pending")
  #expect(answer.status == 200)
  #expect(
    RecordingReply.seen.withLock { $0 } == [
      "PUT /enrollment/authority application/vnd.cerebryte.signed-object",
      "POST /enrollment/requests/pending application/vnd.cerebryte.signed-object",
    ])
}

/// Answers 200 with an empty body, noting each request's method, path and media type.
private final class RecordingReply: URLProtocol, @unchecked Sendable {
  static let seen = Mutex<[String]>([])

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let line =
      "\(request.httpMethod ?? "none") \(url.path) \(request.value(forHTTPHeaderField: "Content-Type") ?? "none")"
    Self.seen.withLock { $0.append(line) }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// A token that supersedes an identity enrolls the new one and revokes the old in the same roster; the request is
/// shown as a replacement whose old key did not sign.
@Test(.timeLimit(.minutes(1))) func aReplacementRevokesTheIdentityItSupersedes() throws {
  let fleet = try Authority()
  try enrollNode(
    "mac-0", key: try SoftwareCompositeSigningKey(), fleetDirectory: fleet.fleetDirectory, clock: fleet.clock)
  var grant = Authority.grant("mac-0b")
  grant.supersedes = "mac-0"
  let issued = try DevelopmentFleet.issueToken(
    fleetDirectory: fleet.fleetDirectory, grant: grant, addressHint: "http://127.0.0.1:23732",
    clock: fleet.clock)
  let device = try fleet.device(issued, id: "mac-0b")
  let shown = try #require(fleet.receive([device.pending.envelope.encoded]).pending.first)
  #expect(shown.replacement == .oldKeyUnavailable)
  let described = EnrollmentCommand.Pending.describe(
    shown, under: try DevelopmentFleet.latestRoster(in: fleet.fleetDirectory).document)
  #expect(described.contains("Replaces:     mac-0 (old_key_unavailable)"))
  #expect(described.contains("\n  Relay:        none\n"))
  let approved = try fleet.approve(device.pending)
  #expect(approved.relay.isEmpty)
  #expect(EnrollmentCommand.Approve.describe(approved).contains("\nRelay:      none"))
  let roster = try StrictJSONBody.decode(
    RosterDocument.self, from: SignedObject(parsing: fleet.read(approved.roster)).body)
  #expect(roster.identities.first { $0.id == "mac-0" }?.status == .revoked)
  #expect(roster.identities.first { $0.id == "mac-0b" }?.status == .active)
  #expect(try fleet.recordLines().last { $0["event"] == "token_issued" }?["supersedes"] == "mac-0")
}

/// A status change is the next roster, signed and checkpointed as a node verifies them; revocation is final, and an
/// id the roster does not list, or a status it has already, writes nothing.
@Test(.timeLimit(.minutes(1))) func statusChangesAreSignedRosters() throws {
  let fleet = try Authority()
  try enrollNode(
    "mac-0", key: try SoftwareCompositeSigningKey(), fleetDirectory: fleet.fleetDirectory, clock: fleet.clock)
  let suspended = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.fleetDirectory, id: "mac-0", status: .suspended, at: Fleet.start)
  #expect(suspended.rosterVersion == 3 && suspended.roster == fleet.file("roster-3.cbo"))
  let key = try DevelopmentFleet.loadKey(fleetDirectory: fleet.fleetDirectory)
  let chain = try DevelopmentFleet.verifiedChain(in: fleet.fleetDirectory, key: key)
  #expect(chain.last?.document.identities.first { $0.id == "mac-0" }?.status == .suspended)
  let trust = FleetTrust(
    fleetID: try #require(chain.last).document.fleetID,
    rosters: .insecureDevelopment(developmentKey: key.publicKey))
  let named = try trust.checkpointVerifier(clock: fleet.clock, replayStore: InMemoryReplayStore()).verify(
    fleet.read(suspended.checkpoint), current: try #require(chain.last), highestEpochSeen: 1)
  #expect(named.rosterVersion == 3)

  #expect(throws: DevelopmentFleetError.statusUnchanged("mac-0", "suspended")) {
    try DevelopmentFleet.setStatus(
      fleetDirectory: fleet.fleetDirectory, id: "mac-0", status: .suspended, at: Fleet.start)
  }
  #expect(throws: DevelopmentFleetError.identityNotListed("mac-9")) {
    try DevelopmentFleet.setStatus(
      fleetDirectory: fleet.fleetDirectory, id: "mac-9", status: .revoked, at: Fleet.start)
  }
  let revoked = try DevelopmentFleet.setStatus(
    fleetDirectory: fleet.fleetDirectory, id: "mac-0", status: .revoked, at: Fleet.start)
  #expect(revoked.rosterVersion == 4)
  #expect(throws: DevelopmentFleetError.identityRevoked("mac-0")) {
    try DevelopmentFleet.setStatus(
      fleetDirectory: fleet.fleetDirectory, id: "mac-0", status: .active, at: Fleet.start)
  }
  #expect(!FileManager.default.fileExists(atPath: fleet.file("roster-5.json")))
}

/// `--kind` defaults to a node, bound to the worker role with its capacity caps; an operator device is bound to
/// operator-submit and has no caps. Caps are refused on anything but a node, and only a node or an operator device
/// is issued a token.
@Test(.timeLimit(.minutes(1))) func aTokenIsForANodeUnlessTheKindSaysAnOperatorDevice() throws {
  let node = try granted(["--dir", "/fleet", "--id", "mac-10"])
  #expect(node.kind == .node)
  #expect(node.bindings == [RoleBinding(role: "worker", scope: nil, expires: nil)])
  #expect(node.capacityCaps == CapacityCaps(memoryBytes: 64 * gib, cpuMillis: 16_000))

  let device = try granted([
    "--dir", "/fleet", "--id", "laptop-5", "--kind", "operator-device", "--device-class", "laptop",
  ])
  #expect(device.kind == .operatorDevice)
  #expect(device.deviceClass == "laptop")
  #expect(device.bindings == [RoleBinding(role: "operator-submit", scope: nil, expires: nil)])
  #expect(device.capacityCaps == nil)

  let roles = try granted([
    "--dir", "/fleet", "--id", "laptop-5", "--kind", "operator-device", "--role", "client",
  ])
  #expect(roles.bindings == [RoleBinding(role: "client", scope: nil, expires: nil)])

  for invalid in [
    ["--kind", "operator-device", "--memory-cap-bytes", "1024"],
    ["--kind", "operator-device", "--cpu-cap-millis", "1000"],
    ["--kind", "agent"], ["--kind", "console"], ["--kind", "client-device"],
    // A tier narrows nothing on a role none of whose permissions takes one.
    ["--tier", "routine"], ["--role", "coordinator", "--tier", "routine"],
  ] {
    #expect(throws: (any Error).self) {
      try EnrollmentCommand.Token.parse(["--dir", "/fleet", "--id", "laptop-5"] + invalid)
    }
  }
}

/// An operator device's token is issued by the development authority as any other, and recorded with its kind.
@Test(.timeLimit(.minutes(1))) func anOperatorDevicesTokenIsIssued() throws {
  let authority = try Authority()
  let grant = try granted([
    "--dir", authority.fleetDirectory, "--id", "laptop-5", "--kind", "operator-device",
  ])
  _ = try DevelopmentFleet.issueToken(
    fleetDirectory: authority.fleetDirectory, grant: grant, addressHint: "127.0.0.1:23732",
    clock: authority.clock)
  let issued = try #require(try authority.recordLines().last)
  #expect(issued["event"] == "token_issued")
  #expect(issued["id"] == "laptop-5")
  #expect(issued["kind"] == "operator-device")
}

/// A role holding a permission only a node may hold is refused at token time for any other kind, as the roster would
/// refuse it at approval.
@Test(.timeLimit(.minutes(1))) func aTokenIsRefusedForABindingTheRosterWouldRefuse() throws {
  for invalid in [
    ["--kind", "operator-device", "--role", "worker"],
    ["--kind", "operator-device", "--role", "coordinator"],
  ] {
    let error = #expect(throws: (any Error).self) {
      try EnrollmentCommand.Token.parse(["--dir", "/fleet", "--id", "laptop-5"] + invalid)
    }
    #expect(
      error.map(EnrollmentCommand.Token.message(for:))
        == "the \(invalid[3]) role holds permissions an identity of kind operator-device may not hold.")
  }
  _ = try EnrollmentCommand.Token.parse(["--dir", "/fleet", "--id", "coordinator-1", "--role", "coordinator"])
  _ = try EnrollmentCommand.Token.parse([
    "--dir", "/fleet", "--id", "laptop-5", "--kind", "operator-device", "--tier", "routine",
  ])
}

/// `--tier` holds every binding to the tiers named, so an operator device with a software key, confirmed remotely,
/// is approvable under the ceiling when they are tiers whose ceremony is `auto`, such as the development fleet's
/// `routine`; without it the same request is refused as `ceiling_exceeded`.
@Test(.timeLimit(.minutes(1))) func aSoftwareKeyOperatorDeviceHeldToAnAutoTierIsApproved() throws {
  for tiers in [["routine"], []] {
    let fleet = try Authority()
    let grant = try granted(
      ["--dir", fleet.fleetDirectory, "--id", "laptop-5", "--kind", "operator-device"]
        + tiers.flatMap { ["--tier", $0] }
    )
    let scope = tiers.isEmpty ? nil : GrantScope(tiers: tiers)
    #expect(grant.bindings == [RoleBinding(role: "operator-submit", scope: scope, expires: nil)])
    let issued = try DevelopmentFleet.issueToken(
      fleetDirectory: fleet.fleetDirectory, grant: grant, addressHint: "127.0.0.1:23732", clock: fleet.clock)
    let authority = try AuthorityPrekey.check(
      issued.prekey.object,
      authorityKey: try DevelopmentFleet.loadKey(fleetDirectory: fleet.fleetDirectory).publicKey
        .rawRepresentation,
      bundle: issued.bundle, clock: fleet.clock)
    let pending = try PendingEnrollment(
      bundle: issued.bundle, authority: authority, kind: .operatorDevice, id: "laptop-5",
      identityKey: EnrollmentKey(
        signer: try SoftwareCompositeSigningKey(),
        protection: KeyProtection(mldsa: .software, ecdsa: .software)),
      replyKey: try PrekeyPrivateKey(), confirmation: .remote)
    let received = try fleet.receive([pending.envelope.encoded])
    #expect(received.pending.first?.ceilingApplies == true)
    if tiers.isEmpty {
      #expect(throws: DevelopmentFleetError.authorityRefused("ceiling_exceeded")) {
        try fleet.approve(pending)
      }
    } else {
      #expect(try fleet.approve(pending).rosterVersion == 2)
    }
  }
}

/// The token's help names each option once.
@Test(.timeLimit(.minutes(1))) func theTokenHelpSaysWhatADeviceClassIs() {
  let help = EnrollmentCommand.Token.helpMessage(columns: 200)
  #expect(help.contains("The device's class."))
  #expect(!help.contains("device's device class"))
}

/// `--send` sends a signed object the coordinator refused `verification_busy` again, the same bytes, up to three times,
/// each after the `Retry-After` the refusal gives, from one second to five: the coordinator checked and recorded
/// nothing of it. Any other refusal, and a fourth busy one, is the answer.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("/busy/2/1/verification_busy", 200, 3, [1, 1]), ("/busy/4/1/verification_busy", 503, 4, [1, 1, 1]),
    ("/busy/1/60/verification_busy", 200, 2, [5]), ("/busy/1/none/verification_busy", 200, 2, [1]),
    ("/busy/1/1/store_unavailable", 503, 1, []),
  ] as [(String, Int, Int, [Int64])])
func aSignedObjectRefusedBusyIsSentAgainAFewTimes(path: String, status: Int, sent: Int, waits: [Int64])
  async throws
{
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [BusyReply.self]
  let coordinator = try LoopbackCoordinator("http://127.0.0.1:9", configuration: configuration)
  let slept = Mutex<[Duration]>([])
  let noted = Mutex<[Int64]>([])
  let answer = try await coordinator.sendWhileBusy(
    Data("object".utf8), to: path, method: "PUT", retrying: { wait in noted.withLock { $0.append(wait) } },
    sleep: { wait in slept.withLock { $0.append(wait) } })
  #expect(answer.status == status)
  #expect(BusyReply.bodies.withLock { $0[path] } == Array(repeating: "object", count: sent))
  #expect(noted.withLock { $0 } == waits)
  #expect(slept.withLock { $0 } == waits.map { .seconds($0) })
}

/// For a path `/busy/<count>/<retry-after or none>/<reason>`, answers its first `count` requests 503 with that reason
/// and `Retry-After`, and every one after 200, noting each request's body under its path.
private final class BusyReply: URLProtocol, @unchecked Sendable {
  static let bodies = Mutex<[String: [String]]>([:])

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let parts = request.url?.path.split(separator: "/").map(String.init) ?? []
    guard let url = request.url, parts.count == 4, let count = Int(parts[1]) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let body = String(decoding: Self.body(of: request), as: UTF8.self)
    let seen = Self.bodies.withLock { bodies in
      bodies[url.path, default: []].append(body)
      return bodies[url.path, default: []].count
    }
    let busy = seen <= count
    let headers = busy && parts[2] != "none" ? ["Retry-After": parts[2]] : [:]
    guard
      let response = HTTPURLResponse(
        url: url, statusCode: busy ? 503 : 200, httpVersion: "HTTP/1.1", headerFields: headers)
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data((busy ? #"{"reason":"\#(parts[3])"}"# : "{}").utf8))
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
    var buffer = [UInt8](repeating: 0, count: 1024)
    while case let read = stream.read(&buffer, maxLength: buffer.count), read > 0 {
      data.append(buffer, count: read)
    }
    return data
  }
}

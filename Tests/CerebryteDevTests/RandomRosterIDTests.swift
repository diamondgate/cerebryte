import CerebryteEnrollment
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import cerebryte_dev

// `enrollment token` without `--id` issues the token for a random roster id, since session hellos show roster ids
// to anyone who sees them, such as a relay (docs/spec/enrollment.md, "Token").

private func isRandomID(_ id: String) -> Bool {
  id.count == EnrollmentGrant.randomIDLength && id.allSatisfy(EnrollmentGrant.randomIDAlphabet.contains)
}

/// `enrollment random-id` prints one random id alone on standard output, so that a shell can keep it, and a new one
/// each time.
@Test(.timeLimit(.minutes(1))) func randomIDPrintsANewIDAlone() async throws {
  var printed: [String] = []
  for _ in 0..<2 {
    let ran = try await LaunchedExecutable.ran("cerebryte-dev", ["enrollment", "random-id"])
    try #require(ran.status == 0, "\(ran.output)")
    printed.append(ran.output)
  }
  #expect(printed.allSatisfy { $0.hasSuffix("\n") && isRandomID(String($0.dropLast())) }, "\(printed)")
  #expect(printed[0] != printed[1])
}

/// A request for another id than the token's does not open, since the box is sealed to the id the device claims;
/// the refusal names the id the token is for, and says to issue a new one, since the coordinator's slot for the token
/// is used up (DocumentedEnrollmentTests).
@Test(.timeLimit(.minutes(1))) func aRequestForAnotherIDIsRefusedNamingTheTokensID() throws {
  let root = try TemporaryDirectory()
  let state = try TemporaryDirectory()
  let directory = root.file("fleet")
  let clock = ManualClock(Fleet.start)
  _ = try DevelopmentFleet.initialize(
    fleetDirectory: directory, coordinatorStateDirectory: state.path, at: Fleet.start)
  let id = EnrollmentGrant.randomID()
  let grant = try EnrollmentCommand.Token.parse(["--dir", directory]).grant(id: id)
  let issued = try DevelopmentFleet.issueToken(
    fleetDirectory: directory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  let mistyped = String(id.dropLast()) + (id.last == "0" ? "1" : "0")
  func receive(as claimed: String) throws -> (
    refused: [DevelopmentFleet.RefusedRequest], droppedRefusals: Int, pending: [PendingApproval]
  ) {
    let device = try deviceRequest(
      issued, id: claimed, key: try SoftwareCompositeSigningKey(), fleetDirectory: directory, clock: clock)
    return try DevelopmentFleet.receiveRequests(
      fleetDirectory: directory,
      answer: try JSONSerialization.data(withJSONObject: [
        "requests": [device.pending.envelope.encoded.base64EncodedString()]
      ]), clock: clock)
  }
  let wrong = try receive(as: mistyped)
  let refused = try #require(wrong.refused.first)
  #expect(wrong.refused.count == 1 && wrong.pending.isEmpty)
  #expect(refused.reason == "payload_unseal_failed" && refused.tokenGrantID == id)
  #expect(
    EnrollmentCommand.Pending.describe(refused)
      == "Refused:  \(try #require(refused.requestID).uuidString.lowercased()) "
      + "(payload_unseal_failed; the token is for \(id); issue a new token)")
  let record = try String(contentsOfFile: "\(directory)/\(DevelopmentFleet.recordFileName)", encoding: .utf8)
    .split(separator: "\n").map { try JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
  #expect(record.last { $0["event"] == "request_refused" }?["id"] == id)
}

/// What `enrollment token` printed: the id it named, the bundle and the prekey the bundle's token is sealed to.
private struct PrintedToken {
  let id: String
  let bundle: EnrollmentBundle
  let prekeyPath: String

  init(_ output: String) throws {
    let lines = output.split(separator: "\n").map(String.init)
    let named = try #require(
      lines.lazy.compactMap { $0.wholeMatch(of: /Token [0-9a-f-]{36} for (\S+), valid 600 s/) }.first)
    id = String(named.output.1)
    bundle = try EnrollmentBundle(parsing: try #require(lines.first { $0.hasPrefix("cerebryte-enroll:") }))
    let prekey = try #require(
      lines.lazy.compactMap { $0.wholeMatch(of: /Authority prekey: (\S+\.cbo)( \(new\))?/) }.first)
    prekeyPath = String(prekey.output.1)
  }
}

/// The built `cerebryte-dev`, as an operator runs it: two tokens issued without `--id` print two random ids, which
/// the record names too, and a node that requests under the first, with the bundle printed beside it, is approved
/// into the next roster under that id and adopts it.
@Test(.timeLimit(.minutes(1))) func aTokenIssuedWithoutAnIDEnrollsUnderTheRandomIDItPrints() async throws {
  let root = try TemporaryDirectory()
  let coordinator = try TemporaryDirectory()
  let directory = root.file("fleet")
  let made = try await LaunchedExecutable.ran(
    "cerebryte-dev", ["fleet", "init", "--dir", directory, "--coordinator-state-dir", coordinator.path])
  try #require(made.status == 0, "\(made.output)")
  var printed: [PrintedToken] = []
  for _ in 0..<2 {
    let ran = try await LaunchedExecutable.ran("cerebryte-dev", ["enrollment", "token", "--dir", directory])
    try #require(ran.status == 0, "\(ran.output)")
    printed.append(try PrintedToken(ran.output))
  }
  #expect(printed.allSatisfy { isRandomID($0.id) }, "\(printed.map(\.id))")
  #expect(printed[0].id != printed[1].id)
  let record = try String(contentsOfFile: "\(directory)/\(DevelopmentFleet.recordFileName)", encoding: .utf8)
    .split(separator: "\n").map { try JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
  #expect(record.filter { $0["event"] == "token_issued" }.map { $0["id"] } == printed.map(\.id))

  let clock = UnguardedSystemClock()
  let token = printed[0]
  let authority = try AuthorityPrekey.check(
    try Data(contentsOf: URL(fileURLWithPath: token.prekeyPath)),
    authorityKey: try DevelopmentFleet.loadKey(fleetDirectory: directory).publicKey.rawRepresentation,
    bundle: token.bundle, clock: clock)
  let replyKey = try PrekeyPrivateKey()
  let pending = try PendingEnrollment(
    bundle: token.bundle, authority: authority, kind: .node, id: token.id,
    identityKey: EnrollmentKey(
      signer: try SoftwareCompositeSigningKey(), protection: KeyProtection(mldsa: .software, ecdsa: .software)
    ),
    replyKey: replyKey, confirmation: .remote)
  let received = try DevelopmentFleet.receiveRequests(
    fleetDirectory: directory,
    answer: try JSONSerialization.data(withJSONObject: [
      "requests": [pending.envelope.encoded.base64EncodedString()]
    ]), clock: clock)
  #expect(received.refused.isEmpty && received.pending.map(\.claim.id) == [token.id])
  let approved = try DevelopmentFleet.approve(
    fleetDirectory: directory, requestID: pending.requestID,
    typedWords: { pending.fingerprint.typedWords.joined(separator: " ") }, clock: clock)
  #expect(approved.rosterVersion == 2)
  let opened = try pending.open(
    try Data(contentsOf: URL(fileURLWithPath: approved.response)), replyKey: replyKey, clock: clock)
  let chain = try (1...2).map { try Data(contentsOf: URL(fileURLWithPath: "\(directory)/roster-\($0).cbo")) }
  let roster = try #require(try opened.adopt(chain: chain, clock: clock).rosters.last?.document)
  #expect(roster.identities.first { $0.id == token.id }?.status == .active)
  #expect(!roster.identities.contains { $0.id == printed[1].id })
}

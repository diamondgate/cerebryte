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

/// Without `--id` a token is for a random id, a new one each time; an id given is kept as given.
@Test(.timeLimit(.minutes(1))) func aTokenWithoutAnIDIsForARandomOne() throws {
  let first = try EnrollmentCommand.Token.parse(["--dir", "/fleet"]).grant()
  let second = try EnrollmentCommand.Token.parse(["--dir", "/fleet", "--kind", "operator-device"]).grant()
  #expect(isRandomID(first.id), "\(first.id)")
  #expect(isRandomID(second.id), "\(second.id)")
  #expect(first.id != second.id)
  #expect(try EnrollmentCommand.Token.parse(["--dir", "/fleet", "--id", "mac-10"]).grant().id == "mac-10")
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

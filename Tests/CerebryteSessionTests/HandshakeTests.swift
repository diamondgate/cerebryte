import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteSession

// The handshake (docs/spec/session.md, "Handshake"): both sides driven against each other, and every refusal.

@Test(.timeLimit(.minutes(1))) func aHandshakeOpensASessionThatCarriesAnExchangeAndCloses() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  #expect(pending.sessionID == initiator.sessionID)
  #expect(pending.initiator == SessionFleet.initiator)
  let (session, finish) = try initiator.accept(pending.accept)
  let responder = try pending.finish(finish)
  #expect(session.sessionID == initiator.sessionID)
  #expect(session.responder == SessionFleet.responder)
  #expect(session.clockOffset == 0)
  #expect(session.clockOffsetBound == 1)
  #expect(responder.initiator == SessionFleet.initiator)

  let request = SessionRequest(method: "GET", path: "/jobs?limit=5")
  #expect(try responder.open(try session.seal(request)) == .request(request))
  let response = SessionResponse(
    status: 200, contentType: "application/json", body: Data(#"{"jobs":[]}"#.utf8))
  #expect(try session.open(try responder.seal(response)) == .response(response))

  let close = try #require(session.close())
  #expect(try responder.open(close) == .closed)
  #expect(session.end == .closed)
  #expect(responder.end == .peerClosed)
}

@Test(.timeLimit(.minutes(1))) func theHandshakeMessagesAreSignedObjectsOfTheirTypes() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let hello = try SignedObject(parsing: initiator.hello)
  #expect(hello.header.objectType == .sessionHello)
  #expect(hello.header.audience == "coordinator")
  #expect(hello.header.signer == .rosterKey(SessionFleet.initiator))
  #expect(hello.header.presenceSigner == nil)
  #expect(hello.header.expiresAt - hello.header.issuedAt == 120)
  #expect(hello.header.rosterVersion == 2)
  #expect(initiator.sessionID.bytes == hello.contentHash.prefix(16))
  let helloBody = try StrictJSONBody.decode(SessionHelloBody.self, from: hello.body)
  #expect(helloBody.responder == SessionFleet.responder)
  #expect(helloBody.publicKey.count == 1216)

  let pending = try fleet.responder().accept(initiator.hello)
  let accept = try SignedObject(parsing: pending.accept)
  #expect(accept.header.objectType == .sessionAccept)
  #expect(accept.header.audience == SessionFleet.initiator)
  #expect(accept.header.signer == .rosterKey(SessionFleet.responder))
  #expect(accept.header.expiresAt - accept.header.issuedAt == 120)
  let acceptBody = try StrictJSONBody.decode(SessionAcceptBody.self, from: accept.body)
  #expect(acceptBody.helloHash == hello.contentHash)
  #expect(acceptBody.publicKey.count == 1216)
  #expect(acceptBody.encapsulation.count == 1120)
}

/// Replay is kept per (signer, unique id), so a session id taken from the unique id alone could be claimed by
/// another signer. It is taken from the hello's content hash, which covers the signer.
@Test(.timeLimit(.minutes(1))) func twoSignersOfOneUniqueIDOpenSessionsOfDifferentIDs() throws {
  let fleet = try SessionFleet()
  let uniqueID = SignedObjectHeader.newUniqueID()
  let responder = fleet.responder()
  var sessionIDs: Set<SessionID> = []
  for signer in [SessionFleet.initiator, Fleet.agent] {
    let initiator = try fleet.initiator(as: signer, uniqueID: uniqueID)
    let pending = try responder.accept(initiator.hello)
    #expect(pending.sessionID == initiator.sessionID)
    #expect(pending.sessionID.bytes != withUnsafeBytes(of: uniqueID.uuid) { Data($0) })
    let (session, finish) = try initiator.accept(pending.accept)
    #expect(try pending.finish(finish).sessionID == session.sessionID)
    sessionIDs.insert(session.sessionID)
  }
  #expect(sessionIDs.count == 2)
}

/// A session id is 16 opaque bytes, not a UUID: a hash prefix has no version or variant. Its one text form is 32
/// lowercase hex digits.
@Test(.timeLimit(.minutes(1))) func aSessionIDIsSixteenBytesWrittenInLowercaseHex() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let id = initiator.sessionID
  #expect(id.bytes == initiator.helloObject.contentHash.prefix(16))
  #expect(id.description == id.bytes.hex)
  #expect(SessionID(id.description) == id)
  #expect(SessionID(bytes: id.bytes) == id)
  let refused = [id.description.uppercased(), String(id.description.dropLast()), id.description + "0", ""]
  for text in refused where text != id.description { #expect(SessionID(text) == nil, "\(text)") }
  #expect(SessionID(String(repeating: "g", count: 32)) == nil)
  #expect(SessionID(bytes: Data(count: 15)) == nil)
  #expect(SessionID(bytes: Data(count: 17)) == nil)
}

/// The responder's clock less the initiator's, from the accept's whole second and the time the handshake took, with
/// how far either way it may be (docs/spec/time.md, "Sessions").
@Test(.timeLimit(.minutes(1)), arguments: [30, -30] as [TimeInterval])
func theInitiatorLearnsTheResponderClockOffset(ahead: TimeInterval) throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder(clock: responderClock(fleet, ahead: ahead)).accept(initiator.hello)
  let session = try initiator.accept(pending.accept).session
  #expect(session.clockOffset == Int64(ahead))
  #expect(session.clockOffsetBound == 1)
}

/// An initiator may sign by one clock and judge by another, as a node signs by its raw clock and judges by its
/// guarded time (docs/spec/time.md, "Two clocks"): its hello is issued at the signing clock, the offset is measured
/// from it, and the accept is judged by the other.
@Test(.timeLimit(.minutes(1))) func anInitiatorSignsByOneClockAndJudgesByTheOther() throws {
  let fleet = try SessionFleet()
  let signing = ManualClock(Fleet.start - 30)
  let initiator = try SessionInitiator(
    identity: fleet.identity(SessionFleet.initiator), responder: SessionFleet.responder, roster: fleet.roster,
    highestEpochSeen: 1, clock: fleet.clock, signingClock: signing, monotonic: ManualSleepClock())
  #expect(try SignedObject(parsing: initiator.hello).header.issuedAt == Fleet.start - 30)
  let pending = try fleet.responder().accept(initiator.hello)
  let (session, finish) = try initiator.accept(pending.accept)
  #expect(session.clockOffset == 30)
  _ = try pending.finish(finish)

  let judgingAhead = ManualClock(Fleet.start + 86_400)
  let late = try SessionInitiator(
    identity: fleet.identity(SessionFleet.initiator), responder: SessionFleet.responder, roster: fleet.roster,
    highestEpochSeen: 1, clock: judgingAhead, signingClock: fleet.clock, monotonic: ManualSleepClock())
  let answered = try fleet.responder().accept(late.hello)
  #expect(throws: SessionRejection.object(.expired)) { try late.accept(answered.accept) }
}

/// An accept slow in coming, by the monotonic clock, widens the bound: the responder read its clock somewhere in
/// between. A step of the initiator's wall clock meanwhile moves neither.
@Test(.timeLimit(.minutes(1))) func aSlowHandshakeWidensTheBoundAndAStepMovesNothing() throws {
  let fleet = try SessionFleet()
  let monotonic = ManualSleepClock()
  let initiator = try fleet.initiator(monotonic: monotonic)
  let pending = try fleet.responder(clock: responderClock(fleet, ahead: 1)).accept(initiator.hello)
  monotonic.advance(by: .seconds(3))
  fleet.clock.advance(by: 30)
  let session = try initiator.accept(pending.accept).session
  #expect(session.clockOffset == 0)
  #expect(session.clockOffsetBound == 3)
}

/// A clock `ahead` seconds from the fleet's.
private func responderClock(_ fleet: SessionFleet, ahead: TimeInterval) -> ManualClock {
  let clock = ManualClock(fleet.clock.unixSeconds)
  clock.advance(by: ahead)
  return clock
}

// MARK: - The hello, at the responder

@Test(.timeLimit(.minutes(1))) func aReplayedHelloIsRefused() throws {
  let fleet = try SessionFleet()
  let responder = fleet.responder()
  let hello = try fleet.initiator().hello
  _ = try responder.accept(hello)
  #expect(throws: SessionRejection.object(.replayed)) { try responder.accept(hello) }
}

@Test(.timeLimit(.minutes(1))) func aHelloRefusedForItsBodyIsNotRecorded() throws {
  let fleet = try SessionFleet()
  let store = InMemoryReplayStore()
  let hello = try fleet.initiator(to: SessionFleet.worker).hello
  #expect(throws: SessionRejection.responderMismatch) {
    try fleet.responder(replayStore: store).accept(hello)
  }
  #expect(store.count == 0)
}

/// An unauthenticated or refused hello costs the responder its checks, never a key: Kr is made once the hello is
/// recorded.
@Test(.timeLimit(.minutes(1))) func theResponderMakesKrOnlyForARecordedHello() throws {
  let fleet = try SessionFleet()
  let store = InMemoryReplayStore()
  let responder = fleet.responder(replayStore: store)
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  // The replay store's size each time a key is made.
  let made = KeysMade()
  let makeKey = { () throws(SessionRejection) -> XWingMLKEM768X25519.PrivateKey in
    made.storeCounts.append(store.count)
    return key
  }
  let refused = try fleet.initiator(to: SessionFleet.worker).hello
  #expect(throws: SessionRejection.responderMismatch) { try responder.accept(refused, makingKey: makeKey) }
  let hello = try fleet.initiator().hello
  _ = try responder.accept(hello, makingKey: makeKey)
  #expect(throws: SessionRejection.object(.replayed)) { try responder.accept(hello, makingKey: makeKey) }
  #expect(made.storeCounts == [1])
}

private final class KeysMade {
  var storeCounts: [Int] = []
}

@Test(.timeLimit(.minutes(1))) func aHelloForAnotherResponderIsRefused() throws {
  let fleet = try SessionFleet()
  let hello = try fleet.initiator(to: SessionFleet.worker).hello
  #expect(throws: SessionRejection.responderMismatch) { try fleet.responder().accept(hello) }
}

@Test(.timeLimit(.minutes(1))) func anExpiredHelloIsRefused() throws {
  let fleet = try SessionFleet()
  let hello = try fleet.initiator().hello
  fleet.clock.advance(by: 241)
  #expect(throws: SessionRejection.object(.expired)) { try fleet.responder().accept(hello) }
}

@Test(.timeLimit(.minutes(1))) func aHelloLivingLongerThanTheHandshakeLifetimeIsRefused() throws {
  let fleet = try SessionFleet()
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  let hello = try fleet.sign(
    .sessionHello,
    SessionHelloBody(responder: SessionFleet.responder, publicKey: key.publicKey.rawRepresentation),
    by: SessionFleet.initiator, audience: "coordinator", lifetime: 121)
  #expect(throws: SessionRejection.object(.lifetimeTooLong)) { try fleet.responder().accept(hello) }
}

@Test(.timeLimit(.minutes(1))) func aHelloOfAnotherSuiteOrAudienceIsRefused() throws {
  let fleet = try SessionFleet()
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  let body = SessionHelloBody(responder: SessionFleet.responder, publicKey: key.publicKey.rawRepresentation)
  let suite2 = try fleet.sign(
    .sessionHello, body, by: SessionFleet.initiator, audience: "coordinator",
    suite: SignatureSuite(rawValue: 2))
  #expect(throws: SessionRejection.object(.unknownSuite)) { try fleet.responder().accept(suite2) }
  let workers = try fleet.sign(.sessionHello, body, by: SessionFleet.initiator, audience: "workers")
  #expect(throws: SessionRejection.object(.wrongAudience)) { try fleet.responder().accept(workers) }
}

@Test(.timeLimit(.minutes(1))) func aHelloWithAKeyHPKERefusesIsRefused() throws {
  let fleet = try SessionFleet()
  let hello = try fleet.sign(
    .sessionHello, SessionHelloBody(responder: SessionFleet.responder, publicKey: Data(count: 1216)),
    by: SessionFleet.initiator, audience: "coordinator")
  #expect(throws: SessionRejection.invalidPublicKey) { try fleet.responder().accept(hello) }
}

/// A session carries no presence evidence, so no handshake message may hold a presence signature.
@Test(.timeLimit(.minutes(1))) func aHelloWithAPresenceSignatureIsRefused() throws {
  let fleet = try SessionFleet()
  let body = SessionHelloBody(
    responder: SessionFleet.responder,
    publicKey: try XWingMLKEM768X25519.PrivateKey.generate().publicKey.rawRepresentation)
  let hello = try fleet.sign(
    .sessionHello, body, by: SessionFleet.initiator, audience: "coordinator",
    presenceKey: fleet.fleet.laptopPresenceKey)
  #expect(throws: SessionRejection.signersNotAuthorized) { try fleet.responder().accept(hello) }
}

@Test(.timeLimit(.minutes(1))) func anyActiveIdentityMayOpenASession() throws {
  let fleet = try SessionFleet()
  for id in [Fleet.mac, Fleet.agent, Fleet.phone, Fleet.console] {
    let initiator = try fleet.initiator(as: id)
    let pending = try fleet.responder().accept(initiator.hello)
    #expect(try pending.finish(try initiator.accept(pending.accept).finish).initiator == id)
  }
}

// MARK: - The accept, at the initiator

/// Ki is dropped with the first accept that passes, so an initiator opens one session.
@Test(.timeLimit(.minutes(1))) func anInitiatorTakesOneAccept() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  _ = try initiator.accept(pending.accept)
  #expect(throws: SessionRejection.pendingEnded) { try initiator.accept(pending.accept) }
}

/// A refused accept leaves Ki in place, so whoever can send junk to the initiator cannot end its handshake.
@Test(.timeLimit(.minutes(1))) func aRefusedAcceptLeavesTheHandshakeOpen() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let otherAccept = try fleet.responder().accept(fleet.initiator().hello).accept
  #expect(throws: SessionRejection.transcriptMismatch) { try initiator.accept(otherAccept) }
  #expect(throws: SessionRejection.object(.malformed)) { try initiator.accept(Data([1, 2, 3])) }
  let (session, finish) = try initiator.accept(pending.accept)
  #expect(try pending.finish(finish).sessionID == session.sessionID)
}

@Test(.timeLimit(.minutes(1))) func anAcceptForAnotherHelloIsRefused() throws {
  let fleet = try SessionFleet()
  let first = try fleet.initiator()
  let second = try fleet.initiator()
  let pending = try fleet.responder().accept(first.hello)
  #expect(throws: SessionRejection.transcriptMismatch) { try second.accept(pending.accept) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptByAnotherNodeThanTheOneNamedIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  let accept = try fleet.sign(
    .sessionAccept,
    SessionAcceptBody(
      helloHash: initiator.helloObject.contentHash, publicKey: key.publicKey.rawRepresentation,
      encapsulation: Data(count: 1120)),
    by: Fleet.linux, audience: SessionFleet.initiator)
  #expect(throws: SessionRejection.responderMismatch) { try initiator.accept(accept) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptFromANodeWithoutRouteIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator(to: SessionFleet.worker)
  let pending = try fleet.responder(as: SessionFleet.worker).accept(initiator.hello)
  #expect(throws: SessionRejection.responderNotRouting) { try initiator.accept(pending.accept) }
}

/// The session relies on the roster for the rest of what routing needs: no verified roster grants `node.route` to
/// an identity that is no node, or with a condition, which a session could never meet.
@Test(.timeLimit(.minutes(1))) func noRosterGrantsRouteToANonNodeOrUnderACondition() throws {
  let fleet = try SessionFleet()
  #expect(throws: RosterRejection.nodeOnlyPermissionBoundToNonNode) {
    try fleet.fleet.successor(of: fleet.roster) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.agent {
        document.identities[index].bindings.append(RoleBinding(role: "router", scope: nil, expires: nil))
      }
    }
  }
  for condition in [GrantCondition.device, .vault, .console] {
    #expect(throws: RosterRejection.conditionNotAllowed) {
      try fleet.fleet.successor(of: fleet.roster) { document in
        for index in document.roles.indices where document.roles[index].name == "router" {
          document.roles[index].grants = [
            Grant(permission: "node.route", scope: GrantScope(), condition: condition)
          ]
        }
      }
    }
  }
}

@Test(.timeLimit(.minutes(1))) func anAcceptFromARouterWhoseBindingExpiredIsRefused() throws {
  let fleet = try SessionFleet()
  let roster = try fleet.fleet.successor(of: fleet.roster) { document in
    for index in document.identities.indices where document.identities[index].id == SessionFleet.responder {
      for binding in document.identities[index].bindings.indices
      where document.identities[index].bindings[binding].role == "router" {
        document.identities[index].bindings[binding].expires = Fleet.start + 10
      }
    }
  }
  let initiator = try SessionInitiator(
    identity: fleet.identity(SessionFleet.initiator), responder: SessionFleet.responder, roster: roster,
    highestEpochSeen: 1, clock: fleet.clock)
  let responder = SessionResponder(
    identity: fleet.identity(SessionFleet.responder), roster: roster, highestEpochSeen: 1, clock: fleet.clock,
    signingClock: fleet.clock, replayStore: InMemoryReplayStore(), maximumAgeSeconds: nil)
  let pending = try responder.accept(initiator.hello)
  fleet.clock.advance(by: 11)
  #expect(throws: SessionRejection.responderNotRouting) { try initiator.accept(pending.accept) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptWithAPresenceSignatureIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let body = SessionAcceptBody(
    helloHash: initiator.helloObject.contentHash,
    publicKey: try XWingMLKEM768X25519.PrivateKey.generate().publicKey.rawRepresentation,
    encapsulation: Data(count: 1120))
  let accept = try fleet.sign(
    .sessionAccept, body, by: SessionFleet.responder, audience: SessionFleet.initiator,
    presenceKey: SessionFleet.responderPresenceKey)
  #expect(throws: SessionRejection.signersNotAuthorized) { try initiator.accept(accept) }
}

@Test(.timeLimit(.minutes(1))) func anExpiredAcceptIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  fleet.clock.advance(by: 241)
  #expect(throws: SessionRejection.object(.expired)) { try initiator.accept(pending.accept) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptOfAnotherSuiteOrAudienceIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  let body = SessionAcceptBody(
    helloHash: initiator.helloObject.contentHash, publicKey: key.publicKey.rawRepresentation,
    encapsulation: Data(count: 1120))
  let suite2 = try fleet.sign(
    .sessionAccept, body, by: SessionFleet.responder, audience: SessionFleet.initiator,
    suite: SignatureSuite(rawValue: 2))
  #expect(throws: SessionRejection.object(.unknownSuite)) { try initiator.accept(suite2) }
  let coordinator = try fleet.sign(.sessionAccept, body, by: SessionFleet.responder, audience: "coordinator")
  #expect(throws: SessionRejection.object(.wrongAudience)) { try initiator.accept(coordinator) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptWithAnEncapsulationHPKERefusesIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let key = try XWingMLKEM768X25519.PrivateKey.generate()
  let accept = try fleet.sign(
    .sessionAccept,
    SessionAcceptBody(
      helloHash: initiator.helloObject.contentHash, publicKey: key.publicKey.rawRepresentation,
      encapsulation: Data(count: 1119)),
    by: SessionFleet.responder, audience: SessionFleet.initiator)
  #expect(throws: SessionRejection.invalidEncapsulation) { try initiator.accept(accept) }
}

@Test(.timeLimit(.minutes(1))) func anAcceptWithAKeyHPKERefusesIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let accept = try fleet.sign(
    .sessionAccept,
    SessionAcceptBody(
      helloHash: initiator.helloObject.contentHash, publicKey: Data(count: 1216),
      encapsulation: Data(count: 1120)),
    by: SessionFleet.responder, audience: SessionFleet.initiator)
  #expect(throws: SessionRejection.invalidPublicKey) { try initiator.accept(accept) }
}

// MARK: - Members of the accept the initiator does not know

/// Members a responder of a later release may add, each advisory. They sit beside the three required members, without
/// `max_age_seconds`, the fourth the initiator knows.
private let advisoryMembers = [
  #""max_age":3600"#, #""advice":{"note":"later","uses":[1,true,null]}"#, #""Hello_Hash":"x""#,
]

/// The initiator ignores a member it does not know, so a responder of a later release can add one, and the session
/// opens and carries an exchange as any other.
@Test(.timeLimit(.minutes(1))) func anAcceptWithMembersTheInitiatorDoesNotKnowOpensASession() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.pendingSession(answering: initiator) { acceptJSON($0, extra: advisoryMembers) }
  let (session, finish) = try initiator.accept(pending.accept)
  let responder = try pending.finish(finish)
  #expect(session.sessionID == responder.sessionID)
  #expect(session.responder == SessionFleet.responder)

  let request = SessionRequest(method: "GET", path: "/jobs?limit=5")
  #expect(try responder.open(try session.seal(request)) == .request(request))
  let response = SessionResponse(status: 204)
  #expect(try session.open(try responder.seal(response)) == .response(response))
}

/// The members the initiator ignores are signed and hashed with the rest of the body: changing one, whether or not
/// the digest is made again, fails the signed-object checks before the body is read.
@Test(.timeLimit(.minutes(1))) func aChangedMemberTheInitiatorIgnoresFailsTheSignature() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.pendingSession(answering: initiator) {
    acceptJSON($0, extra: [#""advice":"value-a""#])
  }
  let signed = try SignedObject(parsing: pending.accept)
  let changedBody = try replacing(Data("value-a".utf8), with: Data("value-b".utf8), in: signed.body)
  let changed = try replacing(signed.body, with: changedBody, in: pending.accept)
  #expect(throws: SessionRejection.object(.bodyDigestMismatch)) { try initiator.accept(changed) }

  let digest = Data(SHA256.hash(data: signed.salt + changedBody))
  let redigested = try replacing(signed.bodyDigest, with: digest, in: changed)
  #expect(throws: SessionRejection.object(.invalidSignature)) { try initiator.accept(redigested) }
  _ = try initiator.accept(pending.accept)
}

/// The accept hash covers every member, so an accept the responder signed for the same hello with other advisory
/// members binds the initiator's finish to another transcript, which the responder's pending session does not open.
@Test(.timeLimit(.minutes(1))) func theAcceptHashBindsTheMembersTheInitiatorIgnores() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  var genuineBody: SessionAcceptBody?
  let pending = try fleet.pendingSession(answering: initiator) { body in
    genuineBody = body
    return acceptJSON(body, extra: [#""advice":"value-a""#])
  }
  let other = try fleet.sign(
    .sessionAccept, encoded: acceptJSON(try #require(genuineBody), extra: [#""advice":"value-b""#]),
    by: SessionFleet.responder, audience: SessionFleet.initiator)
  #expect(try SignedObject(parsing: other).contentHash != SignedObject(parsing: pending.accept).contentHash)
  let (_, finish) = try initiator.accept(other)
  #expect(throws: SessionRejection.frame(.unsealFailed)) { try pending.finish(finish) }
}

/// Ignoring members loosens nothing else: the body must still pass the strict I-JSON scan, members it does not
/// know included, and each of the three members is required and checked as before.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (nil, #""hello_hash":"AAAA""#, .duplicateMemberName),
    (nil, #""advice":1,"advice":2"#, .duplicateMemberName),
    (nil, #""advice":1.5"#, .nonIntegerNumber),
    (nil, #""advice":{"depth":1e2}"#, .nonIntegerNumber),
    (nil, #""advic\u00e9":1"#, .nonASCIIMemberName),
    ("encapsulation", nil, .malformedBody),
    ("hello_hash", #""hello_hash":5"#, .malformedBody),
    ("public_key", #""public_key":null"#, .malformedBody),
    ("encapsulation", #""encapsulation":"not base64!""#, .malformedBody),
  ] as [(String?, String?, StrictJSONBodyError)])
func anAcceptBodyThatIsNotStrictIJSONOrLacksAKnownMemberIsRefused(
  dropping dropped: String?, adding extra: String?, error: StrictJSONBodyError
) throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.pendingSession(answering: initiator) { body in
    acceptJSON(body, dropping: Set(dropped.map { [$0] } ?? []), extra: extra.map { [$0] } ?? [])
  }
  #expect(throws: SessionRejection.body(error)) { try initiator.accept(pending.accept) }
  let genuine = try fleet.responder().accept(initiator.hello)
  _ = try initiator.accept(genuine.accept)
}

/// The rule is the accept's alone: the hello and the finish keep exactly their members.
@Test(.timeLimit(.minutes(1))) func theHelloAndTheFinishStillRefuseAMemberTheyDoNotKnow() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let helloBody = try JSONDecoder().decode(SessionHelloBody.self, from: initiator.helloObject.body)
  let hello = try fleet.sign(
    .sessionHello,
    encoded: Data(
      #"{"responder":"\#(SessionFleet.responder)","public_key":"\#(helloBody.publicKey.base64EncodedString())","advice":1}"#
        .utf8),
    by: SessionFleet.initiator, audience: SessionHandshake.audience)
  #expect(throws: SessionRejection.body(.unknownField)) { try fleet.responder().accept(hello) }

  let pending = try fleet.responder().accept(initiator.hello)
  let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { transcriptHash in
    try fleet.sign(
      .sessionFinish,
      encoded: Data(#"{"transcript_hash":"\#(transcriptHash.base64EncodedString())","advice":1}"#.utf8),
      by: SessionFleet.initiator, audience: SessionHandshake.audience)
  }
  #expect(throws: SessionRejection.body(.unknownField)) { try pending.finish(frame) }
}

// MARK: - The session's maximum age, in the accept

/// The responder states its maximum age in every accept, signed with the rest of the body, and the initiator reads it
/// into the session it opens.
@Test(.timeLimit(.minutes(1))) func theAcceptStatesTheRespondersMaximumAge() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder(maximumAgeSeconds: 300).accept(initiator.hello)
  let body = try StrictJSONBody.decode(
    SessionAcceptBody.self, from: SignedObject(parsing: pending.accept).body)
  #expect(body.maximumAgeSeconds == 300)
  let (session, finish) = try initiator.accept(pending.accept)
  #expect(session.maximumAgeSeconds == 300)
  _ = try pending.finish(finish)
}

/// A responder that states none, as one of an older release, writes no member at all, never `null`; the initiator
/// opens the session as before, with no maximum age.
@Test(.timeLimit(.minutes(1))) func anAcceptThatStatesNoMaximumAgeOpensASessionWithNone() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder(maximumAgeSeconds: nil).accept(initiator.hello)
  let body = try SignedObject(parsing: pending.accept).body
  #expect(body.range(of: Data("max_age_seconds".utf8)) == nil)
  let (session, finish) = try initiator.accept(pending.accept)
  #expect(session.maximumAgeSeconds == nil)
  _ = try pending.finish(finish)
}

/// An initiator of the release before the member, which knows only the three others, decodes this release's accept
/// as before: it ignores `max_age_seconds` as any member it does not know.
@Test(.timeLimit(.minutes(1))) func anInitiatorThatKnowsOnlyTheThreeMembersStillReadsTheAccept() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder(maximumAgeSeconds: 43_200).accept(initiator.hello)
  let body = try SignedObject(parsing: pending.accept).body
  #expect(body.range(of: Data(#""max_age_seconds":43200"#.utf8)) != nil)
  let read = try StrictJSONBody.decode(
    ThreeMemberAccept.self, from: body,
    unknownMembers: .ignored(knownMembers: Set(ThreeMemberAccept.CodingKeys.allCases.map(\.stringValue))))
  #expect(read.helloHash == initiator.helloObject.contentHash)
}

/// The accept's body as an initiator of the release before `max_age_seconds` models it.
private struct ThreeMemberAccept: Codable {
  var helloHash: Data
  var publicKey: Data
  var encapsulation: Data

  enum CodingKeys: String, CodingKey, CaseIterable {
    case helloHash = "hello_hash"
    case publicKey = "public_key"
    case encapsulation
  }
}

/// Every integer from 1 to 86,400 is taken, the ends included.
@Test(.timeLimit(.minutes(1)), arguments: [1, 300, 43_200, 86_400] as [Int64])
func aMaximumAgeWithinItsRangeIsTaken(seconds: Int64) throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.pendingSession(answering: initiator) {
    acceptJSON($0, extra: [#""max_age_seconds":\#(seconds)"#])
  }
  #expect(try initiator.accept(pending.accept).session.maximumAgeSeconds == seconds)
}

/// The member is known, so it is compared strictly: a wrong type or a value out of range is `malformed_body`, and a
/// `null` in place of an omitted member is `unknown_field`. The initiator takes the genuine accept afterwards.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#""3600""#, .malformedBody), ("null", .unknownField), ("0", .malformedBody), ("86401", .malformedBody),
    ("-1", .malformedBody), ("true", .malformedBody), ("{}", .malformedBody), ("[3600]", .malformedBody),
    ("9223372036854775807", .malformedBody), ("99999999999999999999", .malformedBody),
    ("1.5", .nonIntegerNumber), ("36e2", .nonIntegerNumber),
  ] as [(String, StrictJSONBodyError)])
func aMaximumAgeOfTheWrongTypeOrOutOfRangeIsRefused(value: String, error: StrictJSONBodyError) throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.pendingSession(answering: initiator) {
    acceptJSON($0, extra: [#""max_age_seconds":\#(value)"#])
  }
  #expect(throws: SessionRejection.body(error)) { try initiator.accept(pending.accept) }
  _ = try initiator.accept(fleet.responder().accept(initiator.hello).accept)
}

/// The maximum age is signed and in the accept hash like every member: changed on the way, it fails the signature.
@Test(.timeLimit(.minutes(1))) func aChangedMaximumAgeFailsTheSignature() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder(maximumAgeSeconds: 43_200).accept(initiator.hello)
  let signed = try SignedObject(parsing: pending.accept)
  let changedBody = try replacing(Data("43200".utf8), with: Data("86400".utf8), in: signed.body)
  let changed = try replacing(signed.body, with: changedBody, in: pending.accept)
  #expect(throws: SessionRejection.object(.bodyDigestMismatch)) { try initiator.accept(changed) }
  #expect(try initiator.accept(pending.accept).session.maximumAgeSeconds == 43_200)
}

/// `data` with its one occurrence of `old` replaced by `new`.
private func replacing(_ old: Data, with new: Data, in data: Data) throws -> Data {
  let range = try #require(data.range(of: old))
  #expect(data[range.upperBound...].range(of: old) == nil, "more than one occurrence")
  var replaced = data
  replaced.replaceSubrange(range, with: new)
  return replaced
}

// MARK: - The finish, at the responder

@Test(.timeLimit(.minutes(1))) func aFinishWithAWrongTranscriptIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let finish = try fleet.sign(
    .sessionFinish, SessionFinishBody(transcriptHash: initiator.helloObject.contentHash),
    by: SessionFleet.initiator, audience: "coordinator")
  let frame = try fleet.finishFrame(answering: pending.accept, to: initiator, carrying: finish)
  #expect(throws: SessionRejection.transcriptMismatch) { try pending.finish(frame) }
}

/// The finish signs the encapsulation that opens the initiator-to-responder context, so a finish moved to a frame
/// with another encapsulation, or signed without one, does not open the session.
@Test(.timeLimit(.minutes(1))) func aFinishOverAnotherEncapsulationIsRefused() throws {
  let fleet = try SessionFleet()
  for encapsulation in [nil, Data(count: 1120)] {
    let initiator = try fleet.initiator()
    let pending = try fleet.responder().accept(initiator.hello)
    let helloHash = initiator.helloObject.contentHash
    let acceptHash = try SignedObject(parsing: pending.accept).contentHash
    let transcript =
      encapsulation.map {
        Transcript.finishHash(helloHash: helloHash, acceptHash: acceptHash, encapsulation: $0)
      } ?? Data(SHA256.hash(data: helloHash + acceptHash))
    let finish = try fleet.sign(
      .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
      audience: "coordinator")
    let frame = try fleet.finishFrame(answering: pending.accept, to: initiator, carrying: finish)
    #expect(throws: SessionRejection.transcriptMismatch) { try pending.finish(frame) }
  }
}

@Test(.timeLimit(.minutes(1))) func aFinishWhoseSignatureDoesNotVerifyIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { transcript in
    try fleet.sign(
      .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
      audience: "coordinator", signingKey: fleet.fleet.key(Fleet.agent))
  }
  #expect(throws: SessionRejection.object(.invalidSignature)) { try pending.finish(frame) }
}

@Test(.timeLimit(.minutes(1))) func aFinishByAnotherIdentityThanTheHellosIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { transcript in
    try fleet.sign(
      .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: Fleet.agent, audience: "coordinator")
  }
  #expect(throws: SessionRejection.initiatorMismatch) { try pending.finish(frame) }
}

@Test(.timeLimit(.minutes(1))) func aFinishOfAnotherAudienceOrTypeIsRefused() throws {
  let fleet = try SessionFleet()
  let body = SessionFinishBody(transcriptHash: Data(count: 32))
  let cases: [(ObjectType, String, SignedObjectRejection)] = [
    (.sessionFinish, "workers", .wrongAudience), (.sessionHello, "coordinator", .unexpectedObjectType),
  ]
  for (type, audience, rejection) in cases {
    let initiator = try fleet.initiator()
    let pending = try fleet.responder().accept(initiator.hello)
    let finish = try fleet.sign(type, body, by: SessionFleet.initiator, audience: audience)
    let frame = try fleet.finishFrame(answering: pending.accept, to: initiator, carrying: finish)
    #expect(throws: SessionRejection.object(rejection)) { try pending.finish(frame) }
  }
}

@Test(.timeLimit(.minutes(1))) func anExpiredFinishIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let finish = try initiator.accept(pending.accept).finish
  fleet.clock.advance(by: 241)
  #expect(throws: SessionRejection.object(.expired)) { try pending.finish(finish) }
}

@Test(.timeLimit(.minutes(1))) func aFinishWithAPresenceSignatureIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { transcript in
    try fleet.sign(
      .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
      audience: "coordinator", presenceKey: fleet.fleet.laptopPresenceKey)
  }
  #expect(throws: SessionRejection.signersNotAuthorized) { try pending.finish(frame) }
}

@Test(.timeLimit(.minutes(1))) func aPendingSessionTakesOneFinish() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let finish = try initiator.accept(pending.accept).finish
  #expect(throws: SessionRejection.frame(.malformed)) { try pending.finish(finish.dropLast()) }
  #expect(throws: SessionRejection.pendingEnded) { try pending.finish(finish) }

  let other = try fleet.initiator()
  let opened = try fleet.responder().accept(other.hello)
  let otherFinish = try other.accept(opened.accept).finish
  _ = try opened.finish(otherFinish)
  #expect(throws: SessionRejection.pendingEnded) { try opened.finish(otherFinish) }
}

@Test(.timeLimit(.minutes(1))) func aFinishFrameThatDoesNotFitTheSessionIsRefused() throws {
  let fleet = try SessionFleet()
  let initiator = try fleet.initiator()
  let pending = try fleet.responder().accept(initiator.hello)
  let finish = try initiator.accept(pending.accept).finish
  let other = try fleet.initiator()
  let otherPending = try fleet.responder().accept(other.hello)
  #expect(throws: SessionRejection.frame(.wrongSession)) { try otherPending.finish(finish) }

  var flipped = finish
  flipped[flipped.count - 1] ^= 1
  #expect(throws: SessionRejection.frame(.unsealFailed)) { try pending.finish(flipped) }
}

// MARK: Services

/// A session with a model gateway: the hello and the finish are addressed to the gateway's roster id, and the
/// initiator requires `node.model.serve` of the accept's signer. The coordinator's own sessions are as before.
@Test(.timeLimit(.minutes(1))) func aModelSessionIsAddressedToItsGatewayAndOpens() throws {
  let fleet = try SessionFleet(serving: true)
  let initiator = try fleet.initiator(to: SessionFleet.gateway, for: .model)
  #expect(initiator.service == .model)
  let hello = try SignedObject(parsing: initiator.hello)
  #expect(hello.header.audience == SessionFleet.gateway)
  #expect(
    try StrictJSONBody.decode(SessionHelloBody.self, from: hello.body).responder == SessionFleet.gateway)
  let gateway = fleet.responder(as: SessionFleet.gateway, service: .model)
  #expect(gateway.service == .model)
  let pending = try gateway.accept(initiator.hello)
  let (session, finish) = try initiator.accept(pending.accept)
  let responder = try pending.finish(finish)
  #expect(session.responder == SessionFleet.gateway)

  let request = SessionRequest(method: "GET", path: "/models")
  #expect(try responder.open(try session.seal(request)) == .request(request))
  let response = SessionResponse(status: 204)
  #expect(try session.open(try responder.seal(response)) == .response(response))
}

/// The service is the coordinator unless named, on both sides.
@Test(.timeLimit(.minutes(1))) func theServiceIsTheCoordinatorUnlessNamed() throws {
  let fleet = try SessionFleet(serving: true)
  let initiator = try fleet.initiator()
  #expect(initiator.service == .coordinator)
  #expect(try SignedObject(parsing: initiator.hello).header.audience == SessionHandshake.audience)
  #expect(fleet.responder().service == .coordinator)
  #expect(ResponderService.coordinator.permission == .nodeRoute)
  #expect(ResponderService.model.permission == .nodeModelServe)
  #expect(SessionRejection.responderNotServing.reason == "responder_not_serving")
}

/// For the model service, a node that does not hold `node.model.serve` is refused even when it routes; for the
/// coordinator, a gateway is refused, as it does not hold `node.route`.
@Test(.timeLimit(.minutes(1))) func anAcceptByANodeWithoutTheServicesPermissionIsRefused() throws {
  let fleet = try SessionFleet(serving: true)
  for node in [SessionFleet.worker, SessionFleet.responder] {
    let initiator = try fleet.initiator(to: node, for: .model)
    let pending = try fleet.responder(as: node, service: .model).accept(initiator.hello)
    #expect(throws: SessionRejection.responderNotServing) { try initiator.accept(pending.accept) }
  }
  let toGateway = try fleet.initiator(to: SessionFleet.gateway)
  let pending = try fleet.responder(as: SessionFleet.gateway).accept(toGateway.hello)
  #expect(throws: SessionRejection.responderNotRouting) { try toGateway.accept(pending.accept) }
}

/// Each responder answers the audience of its own service alone: a coordinator's hello is refused at a gateway, a
/// gateway's at the coordinator and at another gateway.
@Test(.timeLimit(.minutes(1))) func aResponderTakesOnlyItsServicesAudience() throws {
  let fleet = try SessionFleet(serving: true)
  let toCoordinator = try fleet.initiator(to: SessionFleet.gateway)
  #expect(throws: SessionRejection.object(.wrongAudience)) {
    try fleet.responder(as: SessionFleet.gateway, service: .model).accept(toCoordinator.hello)
  }
  let routedToResponder = try fleet.initiator(to: SessionFleet.responder, for: .model)
  #expect(throws: SessionRejection.object(.wrongAudience)) {
    try fleet.responder().accept(routedToResponder.hello)
  }
  let routedToWorker = try fleet.initiator(to: SessionFleet.worker, for: .model)
  #expect(throws: SessionRejection.object(.wrongAudience)) {
    try fleet.responder(as: SessionFleet.gateway, service: .model).accept(routedToWorker.hello)
  }
}

/// A routed pending session takes only a finish addressed to its gateway, and the coordinator's only one addressed
/// to `coordinator`.
@Test(.timeLimit(.minutes(1))) func aFinishAddressedToAnotherServiceIsRefused() throws {
  let fleet = try SessionFleet(serving: true)
  let cases: [(ResponderService, responder: String, wrong: String)] = [
    (.model, SessionFleet.gateway, SessionHandshake.audience),
    (.coordinator, SessionFleet.responder, SessionFleet.gateway),
  ]
  for (service, responder, wrong) in cases {
    let initiator = try fleet.initiator(to: responder, for: service)
    let pending = try fleet.responder(as: responder, service: service).accept(initiator.hello)
    let frame = try fleet.finishFrame(answering: pending.accept, to: initiator) { transcript in
      try fleet.sign(
        .sessionFinish, SessionFinishBody(transcriptHash: transcript), by: SessionFleet.initiator,
        audience: wrong)
    }
    #expect(throws: SessionRejection.object(.wrongAudience)) { try pending.finish(frame) }
  }
}

/// A routed service is refused with a responder whose roster id is `coordinator` before anything is signed, as the
/// hello's audience would be the coordinator's own and a coordinator would take it as a hello to itself. Under
/// development trust, where one node may hold both `node.route` and `node.model.serve`, such a node could otherwise
/// pass the accept's checks.
@Test(.timeLimit(.minutes(1))) func aRoutedServiceIsRefusedWithAResponderNamedCoordinator() throws {
  let fleet = try SessionFleet(serving: true)
  #expect(fleet.fleet.trust == .development)
  for service in RoutedService.allCases.map(\.service) {
    #expect(throws: SessionRejection.responderNotServing) {
      try fleet.initiator(to: SessionHandshake.audience, for: service)
    }
  }
  #expect(try fleet.initiator(to: SessionHandshake.audience).service == .coordinator)
}

/// Every service but the coordinator's is a routed one, named the same.
@Test(.timeLimit(.minutes(1))) func everyServiceButTheCoordinatorsIsRouted() {
  #expect(RoutedService.allCases.map(\.service) == ResponderService.allCases.filter { $0 != .coordinator })
  #expect(RoutedService.allCases.map(\.rawValue) == RoutedService.allCases.map(\.service.rawValue))
}

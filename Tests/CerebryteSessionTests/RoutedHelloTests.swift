import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteSession

// The coordinator's check of a routed hello (docs/spec/session.md, "Routed sessions"): under its own roster, with the
// audience the hello names, never its own roster id; then the hello's signers, body, responder and key, in that order.
// It records the hello only on commit, and makes no key.

/// The serving fleet's coordinator: ``SessionFleet/responder``, which holds `node.route`.
private let coordinatorID = SessionFleet.responder

private func verifier(_ fleet: SessionFleet, replayStore: any ReplayStore = InMemoryReplayStore())
  -> RoutedHelloVerifier
{
  RoutedHelloVerifier(
    coordinatorID: coordinatorID, roster: fleet.roster, highestEpochSeen: 1, clock: fleet.clock,
    replayStore: replayStore)
}

private func freshKey() throws -> Data {
  try XWingMLKEM768X25519.PrivateKey.generate().publicKey.rawRepresentation
}

/// A hello by the laptop, to the gateway unless told otherwise.
private func hello(
  _ fleet: SessionFleet, audience: String = SessionFleet.gateway, responder: String = SessionFleet.gateway,
  publicKey: Data? = nil, presence: Bool = false, signingKey: SoftwareCompositeSigningKey? = nil
) throws -> Data {
  try fleet.sign(
    .sessionHello, SessionHelloBody(responder: responder, publicKey: try publicKey ?? freshKey()),
    by: SessionFleet.initiator, audience: audience, signingKey: signingKey,
    presenceKey: presence ? fleet.fleet.laptopPresenceKey : nil)
}

@Test(.timeLimit(.minutes(1))) func aRoutedHelloIsCheckedThenRecordedOnlyOnCommit() throws {
  let fleet = try SessionFleet(serving: true)
  let store = InMemoryReplayStore()
  let routed = verifier(fleet, replayStore: store)
  let initiator = try fleet.initiator(to: SessionFleet.gateway, for: .model)
  let checked = try routed.check(initiator.hello)
  #expect(store.count == 0)
  #expect(
    checked.hello
      == RoutedHello(
        hello: initiator.hello, sessionID: initiator.sessionID, initiator: SessionFleet.initiator,
        responder: SessionFleet.gateway))
  #expect(try routed.commit(checked) == checked.hello)
  #expect(store.count == 1)
  #expect(throws: SessionRejection.object(.replayed)) { try routed.check(initiator.hello) }
}

/// Two copies checked at once both pass; only the first recorded opens a session.
@Test(.timeLimit(.minutes(1))) func aCopyCheckedBeforeTheFirstIsRecordedIsRefusedOnCommit() throws {
  let fleet = try SessionFleet(serving: true)
  let routed = verifier(fleet)
  let initiator = try fleet.initiator(to: SessionFleet.gateway, for: .model)
  let first = try routed.check(initiator.hello)
  let second = try routed.check(initiator.hello)
  _ = try routed.commit(first)
  #expect(throws: SessionRejection.object(.replayed)) { try routed.commit(second) }
}

/// The coordinator answers its own sessions as `coordinator` alone: a routed hello addressed to its roster id is
/// refused, as is one addressed to `coordinator`, which is no routed responder's.
@Test(.timeLimit(.minutes(1))) func aHelloAddressedToTheCoordinatorIsNoRoutedHello() throws {
  let fleet = try SessionFleet(serving: true)
  let store = InMemoryReplayStore()
  let toItsID = try fleet.initiator(to: coordinatorID, for: .model).hello
  let toCoordinator = try fleet.initiator(to: coordinatorID).hello
  for hello in [toItsID, toCoordinator] {
    #expect(throws: SessionRejection.object(.wrongAudience)) {
      try verifier(fleet, replayStore: store).check(hello)
    }
  }
  #expect(store.count == 0)
}

/// The audience is refused at its place among the signed-object checks: after the signatures, so a forged hello to the
/// coordinator's own id is refused for its signature.
@Test(.timeLimit(.minutes(1))) func theAudienceIsCheckedAfterTheSignatures() throws {
  let fleet = try SessionFleet(serving: true)
  let forged = try hello(
    fleet, audience: coordinatorID, responder: coordinatorID, signingKey: SoftwareCompositeSigningKey())
  #expect(throws: SessionRejection.object(.invalidSignature)) { try verifier(fleet).check(forged) }
  #expect(throws: SessionRejection.object(.malformed)) { try verifier(fleet).check(Data([1, 2, 3])) }
}

/// The responder's standing is not the verifier's to check: a hello to a node that does not serve passes, to be
/// refused once recorded.
@Test(.timeLimit(.minutes(1))) func aHelloToANodeThatDoesNotServePassesTheVerifier() throws {
  let fleet = try SessionFleet(serving: true)
  let initiator = try fleet.initiator(to: SessionFleet.worker, for: .model)
  #expect(try verifier(fleet).check(initiator.hello).hello.responder == SessionFleet.worker)
}

@Test(.timeLimit(.minutes(1))) func aRoutedHelloIsHeldToEverySignedObjectCheck() throws {
  let fleet = try SessionFleet(serving: true)
  let expiring = try fleet.initiator(to: SessionFleet.gateway, for: .model).hello
  let suspended = try fleet.sign(
    .sessionHello, SessionHelloBody(responder: SessionFleet.gateway, publicKey: try freshKey()),
    by: SessionFleet.suspended, audience: SessionFleet.gateway)
  #expect(throws: SessionRejection.object(.signerNotActive)) { try verifier(fleet).check(suspended) }
  let longLived = try fleet.sign(
    .sessionHello, SessionHelloBody(responder: SessionFleet.gateway, publicKey: try freshKey()),
    by: SessionFleet.initiator, audience: SessionFleet.gateway, lifetime: SessionHandshake.lifetime + 1)
  #expect(throws: SessionRejection.object(.lifetimeTooLong)) { try verifier(fleet).check(longLived) }
  fleet.clock.advance(by: 241)
  #expect(throws: SessionRejection.object(.expired)) { try verifier(fleet).check(expiring) }
}

/// After the signed-object checks: the signers, the body, the responder and the key, each a refusal of its own, and the
/// earlier refused first when a hello fails more than one. Nothing refused is recorded.
@Test(.timeLimit(.minutes(1))) func theHelloIsCheckedInOrderAndARefusedOneIsNotRecorded() throws {
  let fleet = try SessionFleet(serving: true)
  let store = InMemoryReplayStore()
  let badKey = Data(count: 1216)
  let unknownMember = try fleet.sign(
    .sessionHello,
    encoded: Data(
      #"{"responder":"\#(SessionFleet.gateway)","public_key":"\#(try freshKey().base64EncodedString())","x":1}"#
        .utf8),
    by: SessionFleet.initiator, audience: SessionFleet.gateway)
  let presence = try hello(fleet, responder: SessionFleet.worker, publicKey: badKey, presence: true)
  let cases: [(Data, SessionRejection)] = [
    (presence, .signersNotAuthorized),
    (unknownMember, .body(.unknownField)),
    (try hello(fleet, responder: SessionFleet.worker, publicKey: badKey), .responderMismatch),
    (try hello(fleet, publicKey: badKey), .invalidPublicKey),
  ]
  for (hello, rejection) in cases {
    #expect(throws: rejection) { try verifier(fleet, replayStore: store).check(hello) }
  }
  #expect(store.count == 0)
}

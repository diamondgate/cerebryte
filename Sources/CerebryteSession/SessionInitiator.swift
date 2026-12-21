import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// The initiator's side of the handshake (docs/spec/session.md, "Handshake"): it signs a `session-hello` with a
/// fresh key Ki, then checks the responder's `session-accept` under its own roster and answers with the `finish`
/// frame. It takes one accept: the first that passes. A refused accept leaves the handshake as it was.
public final class SessionInitiator: Sendable {
  /// The signed `session-hello`, to send as it is.
  public let hello: Data
  /// The first 16 bytes of the hello's content hash.
  public var sessionID: SessionID { Transcript.sessionID(of: helloObject) }
  /// The roster id of the responder the hello is for.
  public let responder: String
  let helloObject: SignedObject
  let identity: SessionIdentity
  let verifier: HandshakeVerifier
  /// What the finish is issued at.
  let signingClock: any SigningClock
  /// Ki, until an accept passes.
  private let ephemeral: Mutex<XWingMLKEM768X25519.PrivateKey?>

  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  public convenience init(
    identity: SessionIdentity, responder: String, roster: VerifiedRoster, highestEpochSeen: UInt64,
    clock: any VerifyingClock & SigningClock
  ) throws(SessionRejection) {
    let key = try generateEphemeralKey()
    let hello = try identity.sign(
      .sessionHello, body: SessionHelloBody(responder: responder, publicKey: key.publicKey.rawRepresentation),
      audience: SessionHandshake.audience, roster: roster, clock: clock)
    self.init(
      hello: hello, responder: responder, identity: identity,
      verifier: HandshakeVerifier(roster: roster, highestEpochSeen: highestEpochSeen, clock: clock),
      signingClock: clock, ephemeral: key)
  }

  /// From a hello already signed with `ephemeral`.
  init(
    hello: SignedObject, responder: String, identity: SessionIdentity, verifier: HandshakeVerifier,
    signingClock: any SigningClock, ephemeral: XWingMLKEM768X25519.PrivateKey
  ) {
    self.hello = hello.encoded
    helloObject = hello
    self.responder = responder
    self.identity = identity
    self.verifier = verifier
    self.signingClock = signingClock
    self.ephemeral = Mutex(ephemeral)
  }

  /// Checks `accept`: every signed-object check under the initiator's roster, addressed to the initiator; signed
  /// by the responder named, with the hello's suite; that responder an active `node` holding `node.route`; then
  /// the hello's hash, Kr and the encapsulation. Answers with the open session and the `finish` frame to send,
  /// and drops Ki. Once an accept has passed, every later one is `pendingEnded`.
  public func accept(_ encoded: Data) throws(SessionRejection) -> (session: InitiatorSession, finish: Data) {
    // The checks that need no Ki run outside the lock, so a flood of junk accepts does not hold it.
    let checked = try check(encoded)
    return try ephemeral.withLock {
      (held: inout XWingMLKEM768X25519.PrivateKey?) throws(SessionRejection) -> (
        session: InitiatorSession, finish: Data
      ) in
      guard let key = held else { throw .pendingEnded }
      let opened = try open(checked, with: key)
      held = nil
      return opened
    }
  }

  /// An accept that passed every check but the encapsulation, which needs Ki.
  private struct CheckedAccept {
    let accept: SignedObject
    let body: SessionAcceptBody
    let responderKey: XWingMLKEM768X25519.PublicKey
  }

  private func check(_ encoded: Data) throws(SessionRejection) -> CheckedAccept {
    let accept = try verifier.check(encoded, as: .sessionAccept, audience: identity.id)
    guard accept.header.presenceSigner == nil else { throw .signersNotAuthorized }
    guard accept.header.signer == .rosterKey(responder) else { throw .responderMismatch }
    guard accept.header.suite == helloObject.header.suite else { throw .suiteMismatch }
    guard isRouting(responder) else { throw .responderNotRouting }
    let body = try decodeBody(SessionAcceptBody.self, of: accept)
    guard body.helloHash == helloObject.contentHash else { throw .transcriptMismatch }
    return CheckedAccept(accept: accept, body: body, responderKey: try sealableKey(body.publicKey))
  }

  private func open(
    _ checked: CheckedAccept, with ki: XWingMLKEM768X25519.PrivateKey
  ) throws(SessionRejection) -> (session: InitiatorSession, finish: Data) {
    let accept = checked.accept
    let body = checked.body
    let responderKey = checked.responderKey
    let helloHash = helloObject.contentHash
    let recipient: HPKE.Recipient
    do {
      recipient = try HPKE.Recipient(
        privateKey: ki, ciphersuite: SealedBox.ciphersuite,
        info: Transcript.r2iInfo(helloHash: helloHash, responderKey: body.publicKey),
        encapsulatedKey: body.encapsulation)
    } catch {
      throw .invalidEncapsulation
    }
    let acceptHash = accept.contentHash
    var sender: HPKE.Sender
    do {
      sender = try HPKE.Sender(
        recipientKey: responderKey, ciphersuite: SealedBox.ciphersuite,
        info: Transcript.i2rInfo(helloHash: helloHash, acceptHash: acceptHash))
    } catch {
      throw .sealingFailed
    }
    let finish = try identity.sign(
      .sessionFinish,
      body: SessionFinishBody(
        transcriptHash: Transcript.finishHash(
          helloHash: helloHash, acceptHash: acceptHash, encapsulation: sender.encapsulatedKey)),
      audience: SessionHandshake.audience, roster: verifier.roster, clock: signingClock)
    let frame: Data
    do {
      frame = try Frame.seal(
        finish.encoded, header: FrameHeader(type: .finish, sessionID: sessionID, counter: 0),
        encapsulation: sender.encapsulatedKey, with: &sender)
    } catch {
      throw .sealingFailed
    }
    let session = InitiatorSession(
      channel: SessionChannel(
        sessionID: sessionID, sender: sender, recipient: recipient, sent: 1, received: 0),
      responder: responder, clockOffset: accept.header.issuedAt - wholeSeconds(verifier.clock.now()))
    return (session, frame)
  }

  /// Whether `id` holds `node.route` now: an active, unexpired identity with a live binding to it. A session
  /// carries no evidence beyond its signer. A verified roster grants `node.route` only to nodes and only with no
  /// condition, so this is an active node's unconditioned grant.
  private func isRouting(_ id: String) -> Bool {
    GrantEvaluator(roster: verifier.roster).holds(
      .nodeRoute, by: id, evidence: .none, at: wholeSeconds(verifier.clock.now())) == .allowed
  }
}

// Keeps Ki out of logs, string interpolation and dump().
extension SessionInitiator: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "SessionInitiator(\(sessionID))" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

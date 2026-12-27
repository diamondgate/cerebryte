import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// The responder's side of the handshake (docs/spec/session.md, "Handshake"): it checks a `session-hello` as a
/// signed request from any active identity, records it against replay, and only then makes a fresh key Kr and
/// signs its `session-accept`. It answers the one audience of its service: `coordinator` for the coordinator's own
/// sessions, its own roster id for a routed service.
public struct SessionResponder: Sendable {
  public let identity: SessionIdentity
  /// The service it answers hellos for.
  public let service: ResponderService
  let verifier: HandshakeVerifier
  let replayStore: any ReplayStore
  private let signingClock: any SigningClock
  private let maximumAgeSeconds: Int64?

  /// The roster, highest epoch seen, clock and replay store are those the responder checks signed requests with.
  ///
  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  /// - Parameter signingClock: what the accept is issued at: the responder's own clock as it reads, which may be
  ///   behind the clock it judges by (docs/spec/time.md, "Two clocks").
  /// - Parameter maximumAgeSeconds: the maximum age the responder keeps a session for, which each accept states as
  ///   `max_age_seconds`, within ``SessionAcceptBody/maximumAgeRange``; nil to state none, as a responder of an
  ///   older release did.
  /// - Parameter service: the service it answers, which sets the audience of the hellos and finishes it takes. The
  ///   coordinator answers only ``ResponderService/coordinator``.
  public init(
    identity: SessionIdentity, service: ResponderService = .coordinator, roster: VerifiedRoster,
    highestEpochSeen: UInt64, clock: any VerifyingClock, signingClock: any SigningClock,
    replayStore: any ReplayStore, maximumAgeSeconds: Int64?
  ) {
    self.identity = identity
    self.service = service
    verifier = HandshakeVerifier(roster: roster, highestEpochSeen: highestEpochSeen, clock: clock)
    self.signingClock = signingClock
    self.replayStore = replayStore
    self.maximumAgeSeconds = maximumAgeSeconds
  }

  /// Checks `hello`: every signed-object check, replay included, under the responder's roster, audience its
  /// service's; then its body, which must name this responder and carry a key HPKE will encapsulate to. The
  /// hello is recorded against replay before anything is made, so the session id is used once.
  public func accept(_ hello: Data) throws(SessionRejection) -> PendingSession {
    try accept(hello, makingKey: generateEphemeralKey)
  }

  /// - Parameter makeKey: makes Kr, called only once the hello is recorded.
  func accept(
    _ encoded: Data, makingKey makeKey: () throws(SessionRejection) -> XWingMLKEM768X25519.PrivateKey
  ) throws(SessionRejection) -> PendingSession {
    let audience = service.audience(for: identity.id)
    let helloVerifier = verifier.verifier(audience: audience, replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try helloVerifier.check(
        encoded, expecting: .sessionHello, signers: verifier.roster,
        highestEpochSeen: verifier.highestEpochSeen)
    } catch {
      throw .object(error)
    }
    let hello = checked.object
    guard hello.header.presenceSigner == nil, case .rosterKey(let initiator) = hello.header.signer else {
      throw .signersNotAuthorized
    }
    let body = try decodeBody(SessionHelloBody.self, of: hello)
    guard body.responder == identity.id else { throw .responderMismatch }
    let initiatorKey = try sealableKey(body.publicKey)
    do {
      _ = try helloVerifier.commit(checked)
    } catch {
      throw .object(error)
    }

    let ephemeral = try makeKey()
    let helloHash = hello.contentHash
    let responderKey = ephemeral.publicKey.rawRepresentation
    let sender: HPKE.Sender
    do {
      sender = try HPKE.Sender(
        recipientKey: initiatorKey, ciphersuite: SealedBox.ciphersuite,
        info: Transcript.r2iInfo(helloHash: helloHash, responderKey: responderKey))
    } catch {
      throw .sealingFailed
    }
    let accept = try identity.sign(
      .sessionAccept,
      body: SessionAcceptBody(
        helloHash: helloHash, publicKey: responderKey, encapsulation: sender.encapsulatedKey,
        maximumAgeSeconds: maximumAgeSeconds),
      audience: initiator, roster: verifier.roster, clock: signingClock)
    return PendingSession(
      accept: accept.encoded, sessionID: Transcript.sessionID(of: hello), initiator: initiator,
      state: PendingSession.State(
        ephemeral: ephemeral, sender: sender, helloHash: helloHash, acceptHash: accept.contentHash,
        verifier: verifier, audience: audience))
  }
}

/// A session the responder has accepted and the initiator has yet to finish. It takes one `finish` frame: the
/// first, whether it opens the session or is refused.
public final class PendingSession: Sendable {
  struct State: Sendable {
    let ephemeral: XWingMLKEM768X25519.PrivateKey
    let sender: HPKE.Sender
    let helloHash: Data
    let acceptHash: Data
    let verifier: HandshakeVerifier
    /// The hello's audience, which the finish must carry too.
    let audience: String
  }

  /// The signed `session-accept`, to send as it is.
  public let accept: Data
  /// The first 16 bytes of the hello's content hash.
  public let sessionID: SessionID
  /// The hello's signer.
  public let initiator: String
  private let state: Mutex<State?>

  init(accept: Data, sessionID: SessionID, initiator: String, state: State) {
    self.accept = accept
    self.sessionID = sessionID
    self.initiator = initiator
    self.state = Mutex(state)
  }

  /// Opens the `finish` frame with Kr and checks the `session-finish` it holds: every signed-object check under
  /// the roster the hello was checked under, audience the hello's; signed by the hello's signer; the transcript
  /// hash. Kr is dropped whatever the outcome.
  public func finish(_ data: Data) throws(SessionRejection) -> ResponderSession {
    guard let taken = state.withLock({ $0.take() }) else { throw .pendingEnded }
    let frame: Frame
    do {
      frame = try Frame(parsing: data)
    } catch {
      throw .frame(error)
    }
    guard frame.header.sessionID == sessionID else { throw .frame(.wrongSession) }
    guard frame.header.type == .finish, let encapsulation = frame.encapsulation else {
      throw .frame(.unexpectedType)
    }
    guard frame.header.counter == 0 else { throw .frame(.counterOutOfOrder) }
    var recipient: HPKE.Recipient
    do {
      recipient = try HPKE.Recipient(
        privateKey: taken.ephemeral, ciphersuite: SealedBox.ciphersuite,
        info: Transcript.i2rInfo(helloHash: taken.helloHash, acceptHash: taken.acceptHash),
        encapsulatedKey: encapsulation)
    } catch {
      throw .invalidEncapsulation
    }
    let payload: Data
    do {
      payload = try frame.open(with: &recipient)
    } catch {
      throw .frame(error)
    }
    let finish = try taken.verifier.check(payload, as: .sessionFinish, audience: taken.audience)
    guard finish.header.presenceSigner == nil else { throw .signersNotAuthorized }
    guard finish.header.signer == .rosterKey(initiator) else { throw .initiatorMismatch }
    let body = try decodeBody(SessionFinishBody.self, of: finish)
    guard
      body.transcriptHash
        == Transcript.finishHash(
          helloHash: taken.helloHash, acceptHash: taken.acceptHash, encapsulation: encapsulation)
    else { throw .transcriptMismatch }
    return ResponderSession(
      channel: SessionChannel(
        sessionID: sessionID, sender: taken.sender, recipient: recipient, sent: 0, received: 1),
      initiator: initiator)
  }
}

// Keeps Kr out of logs, string interpolation and dump().
extension PendingSession: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "PendingSession(\(sessionID))" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

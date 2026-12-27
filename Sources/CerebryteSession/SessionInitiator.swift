import CerebryteCore
import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// The initiator's side of the handshake (docs/spec/session.md, "Handshake"): it signs a `session-hello` with a
/// fresh key Ki, then checks the responder's `session-accept` under its own roster and answers with the `finish`
/// frame. It takes one accept: the first that passes. A refused accept leaves the handshake as it was. The service it
/// opens chooses the audience of the hello and the finish and the permission it requires of the responder.
public final class SessionInitiator: Sendable {
  /// The signed `session-hello`, to send as it is.
  public let hello: Data
  /// The first 16 bytes of the hello's content hash.
  public var sessionID: SessionID { Transcript.sessionID(of: helloObject) }
  /// The roster id of the responder the hello is for.
  public let responder: String
  /// The service the hello opens.
  public let service: ResponderService
  let helloObject: SignedObject
  let identity: SessionIdentity
  let verifier: HandshakeVerifier
  /// What the finish is issued at.
  let signingClock: any SigningClock
  /// When the hello was made, which times the handshake for the clock offset.
  let start: HandshakeStart
  /// Ki, until an accept passes.
  private let ephemeral: Mutex<XWingMLKEM768X25519.PrivateKey?>

  /// - Parameters:
  ///   - highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  ///   - monotonic: the clock the handshake is timed on, for the clock offset: one that never steps.
  public convenience init(
    identity: SessionIdentity, responder: String, service: ResponderService = .coordinator,
    roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock & SigningClock,
    monotonic: any Clock<Duration> = ContinuousClock()
  ) throws(SessionRejection) {
    try self.init(
      identity: identity, responder: responder, service: service, roster: roster,
      highestEpochSeen: highestEpochSeen, clock: clock, signingClock: clock, monotonic: monotonic)
  }

  /// Refuses a service other than the coordinator's with a responder whose roster id is `coordinator` as
  /// ``SessionRejection/responderNotServing``, before anything is signed: that hello's audience would be the
  /// coordinator's own, so it could not be told from a hello to the coordinator.
  ///
  /// - Parameters:
  ///   - clock: what the accept is judged by.
  ///   - signingClock: what the hello and the finish are issued at, and the clock offset measured from.
  public convenience init(
    identity: SessionIdentity, responder: String, service: ResponderService = .coordinator,
    roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock,
    signingClock: any SigningClock, monotonic: any Clock<Duration> = ContinuousClock()
  ) throws(SessionRejection) {
    guard service == .coordinator || responder != SessionHandshake.audience else {
      throw .responderNotServing
    }
    let start = HandshakeStart(clock: signingClock, monotonic: monotonic)
    let key = try generateEphemeralKey()
    let hello = try identity.sign(
      .sessionHello, body: SessionHelloBody(responder: responder, publicKey: key.publicKey.rawRepresentation),
      audience: service.audience(for: responder), roster: roster, clock: signingClock)
    self.init(
      hello: hello, responder: responder, service: service, identity: identity,
      verifier: HandshakeVerifier(roster: roster, highestEpochSeen: highestEpochSeen, clock: clock),
      signingClock: signingClock, start: start, ephemeral: key)
  }

  /// From a hello already signed with `ephemeral` for `service`, made at `start`.
  init(
    hello: SignedObject, responder: String, service: ResponderService = .coordinator,
    identity: SessionIdentity, verifier: HandshakeVerifier, signingClock: any SigningClock,
    start: HandshakeStart, ephemeral: XWingMLKEM768X25519.PrivateKey
  ) {
    self.hello = hello.encoded
    helloObject = hello
    self.responder = responder
    self.service = service
    self.identity = identity
    self.verifier = verifier
    self.signingClock = signingClock
    self.start = start
    self.ephemeral = Mutex(ephemeral)
  }

  /// Checks `accept`: every signed-object check under the initiator's roster, addressed to the initiator; signed
  /// by the responder named, with the hello's suite; that responder an active `node` holding the service's
  /// permission; then the hello's hash, Kr and the encapsulation. Answers with the open session and the `finish` frame
  /// to send, and drops Ki. Once an accept has passed, every later one is `pendingEnded`.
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
    guard holdsService(responder) else { throw service.notHeld }
    // Any other member is advisory, so a later responder can add one. Its bytes are signed and in the accept hash
    // all the same; the signed-object checks above ran before any of the body was read.
    let body = try decodeBody(
      SessionAcceptBody.self, of: accept,
      unknownMembers: .ignored(knownMembers: SessionAcceptBody.memberNames))
    if let age = body.maximumAgeSeconds, !SessionAcceptBody.maximumAgeRange.contains(age) {
      throw .body(.malformedBody)
    }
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
      audience: service.audience(for: responder), roster: verifier.roster, clock: signingClock)
    let frame: Data
    do {
      frame = try Frame.seal(
        finish.encoded, header: FrameHeader(type: .finish, sessionID: sessionID, counter: 0),
        encapsulation: sender.encapsulatedKey, with: &sender)
    } catch {
      throw .sealingFailed
    }
    let offset = HandshakeClockOffset(
      helloAtMilliseconds: start.milliseconds, elapsedMilliseconds: start.elapsedMilliseconds(),
      acceptIssuedAt: accept.header.issuedAt)
    let session = InitiatorSession(
      channel: SessionChannel(
        sessionID: sessionID, sender: sender, recipient: recipient, sent: 1, received: 0),
      responder: responder, clockOffset: offset.offsetSeconds, clockOffsetBound: offset.boundSeconds,
      maximumAgeSeconds: body.maximumAgeSeconds)
    return (session, frame)
  }

  /// Whether `id` holds the service's permission now: an active, unexpired identity with a live binding to it. A
  /// session carries no evidence beyond its signer. A verified roster grants `node.route` and `node.model.serve` only
  /// to nodes and only with no condition, so this is an active node's unconditioned grant.
  private func holdsService(_ id: String) -> Bool {
    GrantEvaluator(roster: verifier.roster).holds(
      service.permission, by: id, evidence: .none, at: wholeSeconds(verifier.clock.now())) == .allowed
  }
}

/// The initiator's clock as a handshake starts, and the monotonic clock that times it from then.
struct HandshakeStart: Sendable {
  /// Whole Unix milliseconds, read after the monotonic clock, so the time since is never measured short.
  let milliseconds: Int64
  private let elapsed: @Sendable () -> Duration

  init(clock: any WallClock, monotonic: any Clock<Duration>) {
    elapsed = Self.stopwatch(monotonic)
    milliseconds = wholeMilliseconds(clock.now())
  }

  /// What the monotonic clock has measured since, in milliseconds rounded up; none for a clock gone back.
  func elapsedMilliseconds() -> Int64 {
    let (seconds, attoseconds) = elapsed().components
    guard seconds >= 0, seconds > 0 || attoseconds > 0 else { return 0 }
    let (whole, overflowed) = seconds.multipliedReportingOverflow(by: 1_000)
    let (rounded, past) = whole.addingReportingOverflow(
      (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000)
    return overflowed || past ? .max : rounded
  }

  private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
  }
}

// Keeps Ki out of logs, string interpolation and dump().
extension SessionInitiator: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "SessionInitiator(\(sessionID))" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

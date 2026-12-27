import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation

@testable import CerebryteSession

/// The test fleet at roster version 2, which adds a `router` role granting `node.route` and binds it to
/// ``responder``, a node, and suspends ``suspended``. ``initiator`` is the operator's laptop. The
/// responder also has a presence key, ``responderPresenceKey``, so that a presence signature by it verifies. A
/// serving fleet is at roster version 3 instead, which also writes out the built-in `model-gateway` role and binds it
/// alone to ``gateway``.
struct SessionFleet {
  static let initiator = Fleet.laptop
  static let responder = Fleet.otherMac
  /// A node without `node.route` or `node.model.serve`.
  static let worker = Fleet.mac
  /// In a serving fleet, a node holding `node.model.serve`, a model gateway, without `node.route`.
  static let gateway = Fleet.linux
  /// An identity whose roster entry is suspended, so what it signs is `signer_not_active`.
  static let suspended = Fleet.otherAgent
  /// The maximum age ``responder(as:service:replayStore:clock:maximumAgeSeconds:)`` states unless told otherwise: the
  /// coordinator's default.
  static let maximumAgeSeconds: Int64 = 43_200

  let fleet: Fleet
  let roster: VerifiedRoster
  var clock: ManualClock { fleet.clock }

  static var responderPresenceKey: SoftwareCompositeSigningKey {
    get throws { try presenceKey.get() }
  }
  private static let presenceKey = Result { try SoftwareCompositeSigningKey() }

  private static let routingRoster = Result {
    let fleet = try Fleet()
    let presence = try presenceKey.get()
    return try fleet.successor(of: fleet.roster) { document in
      document.roles.append(
        RosterRole(
          name: "router", builtin: false,
          grants: [Grant(permission: "node.route", scope: GrantScope(), condition: .none)]))
      for index in document.identities.indices where document.identities[index].id == responder {
        document.identities[index].bindings.append(RoleBinding(role: "router", scope: nil, expires: nil))
        document.identities[index].presenceKey = RosterPublicKey(
          publicKey: presence.publicKey.rawRepresentation,
          protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
      }
      for index in document.identities.indices where document.identities[index].id == suspended {
        document.identities[index].status = .suspended
      }
    }
  }

  private static let servingRoster = Result {
    try Fleet().successor(of: routingRoster.get()) { document in
      document.roles.append(
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
            Grant(permission: $0, scope: GrantScope(), condition: .none)
          }))
      for index in document.identities.indices where document.identities[index].id == gateway {
        document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
      }
    }
  }

  /// - Parameter serving: whether the fleet is at roster version 3, with ``gateway`` serving.
  init(serving: Bool = false) throws {
    fleet = try Fleet()
    roster = try (serving ? Self.servingRoster : Self.routingRoster).get()
  }

  func identity(_ id: String) -> SessionIdentity { SessionIdentity(id: id, key: fleet.key(id)) }

  func initiator(
    as id: String = SessionFleet.initiator, to responder: String = SessionFleet.responder,
    for service: ResponderService = .coordinator, monotonic: any Clock<Duration> = ManualSleepClock()
  ) throws -> SessionInitiator {
    try SessionInitiator(
      identity: identity(id), responder: responder, service: service, roster: roster, highestEpochSeen: 1,
      clock: clock, monotonic: monotonic)
  }

  /// An initiator whose hello carries `uniqueID`, as a signer reusing another's unique id would sign it.
  func initiator(as id: String, uniqueID: UUID) throws -> SessionInitiator {
    let key = try XWingMLKEM768X25519.PrivateKey.generate()
    let hello = try identity(id).sign(
      .sessionHello,
      body: SessionHelloBody(responder: SessionFleet.responder, publicKey: key.publicKey.rawRepresentation),
      audience: SessionHandshake.audience, roster: roster, clock: clock, uniqueID: uniqueID)
    return SessionInitiator(
      hello: hello, responder: SessionFleet.responder, identity: identity(id),
      verifier: HandshakeVerifier(roster: roster, highestEpochSeen: 1, clock: clock),
      signingClock: clock, start: HandshakeStart(clock: clock, monotonic: ManualSleepClock()), ephemeral: key)
  }

  /// - Parameters:
  ///   - clock: what the responder reads and signs by, the fleet's unless given.
  ///   - maximumAgeSeconds: what its accepts state as the session's maximum age; nil for none, as a responder of an
  ///     older release.
  func responder(
    as id: String = SessionFleet.responder, service: ResponderService = .coordinator,
    replayStore: any ReplayStore = InMemoryReplayStore(), clock: ManualClock? = nil,
    maximumAgeSeconds: Int64? = SessionFleet.maximumAgeSeconds
  ) -> SessionResponder {
    let clock = clock ?? self.clock
    return SessionResponder(
      identity: identity(id), service: service, roster: roster, highestEpochSeen: 1, clock: clock,
      signingClock: clock,
      replayStore: replayStore, maximumAgeSeconds: maximumAgeSeconds)
  }

  /// A whole handshake between ``initiator`` and ``responder``.
  func open() throws -> (initiator: InitiatorSession, responder: ResponderSession) {
    let handshake = try initiator()
    let pending = try responder().accept(handshake.hello)
    let (session, finish) = try handshake.accept(pending.accept)
    return (session, try pending.finish(finish))
  }

  /// Signs a handshake message with chosen fields, as an attacker or a broken peer might.
  func sign(
    _ type: ObjectType, _ body: some Encodable, by signer: String, audience: String,
    issuedAt: Int64? = nil, lifetime: Int64 = SessionHandshake.lifetime,
    signingKey: SoftwareCompositeSigningKey? = nil, suite: SignatureSuite = .compositeMLDSA65ECDSAP256,
    presenceKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    try sign(
      type, encoded: JSONEncoder().encode(body), by: signer, audience: audience, issuedAt: issuedAt,
      lifetime: lifetime, signingKey: signingKey, suite: suite, presenceKey: presenceKey)
  }

  /// Signs a handshake message whose body is `body` exactly, as no encoder would write it.
  func sign(
    _ type: ObjectType, encoded body: Data, by signer: String, audience: String,
    issuedAt: Int64? = nil, lifetime: Int64 = SessionHandshake.lifetime,
    signingKey: SoftwareCompositeSigningKey? = nil, suite: SignatureSuite = .compositeMLDSA65ECDSAP256,
    presenceKey: SoftwareCompositeSigningKey? = nil
  ) throws -> Data {
    let issued = issuedAt ?? clock.unixSeconds
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: suite, objectType: type, fleetID: Fleet.fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime,
      epoch: 1, rosterVersion: roster.rosterVersion, signer: .rosterKey(signer),
      presenceSigner: presenceKey.map { _ in .rosterKey(signer) }, audience: audience)
    var signers: [ObjectSigner] = [.identity(.rosterKey(signer), signingKey ?? fleet.key(signer))]
    if let presenceKey { signers.append(.presence(.rosterKey(signer), presenceKey)) }
    return try SignedObject.sign(header: header, body: body, signers: signers).encoded
  }

  /// The responder's pending session for `hello`, made as ``SessionResponder`` makes one, but with an accept whose
  /// body is what `body` writes from the members it would sign: as a responder of a later release, or a broken
  /// one, might answer.
  func pendingSession(
    answering hello: SessionInitiator, body: (SessionAcceptBody) throws -> Data
  ) throws -> PendingSession {
    let helloBody = try JSONDecoder().decode(SessionHelloBody.self, from: hello.helloObject.body)
    let helloHash = hello.helloObject.contentHash
    let kr = try XWingMLKEM768X25519.PrivateKey.generate()
    let sender = try HPKE.Sender(
      recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: helloBody.publicKey),
      ciphersuite: SealedBox.ciphersuite,
      info: Transcript.r2iInfo(helloHash: helloHash, responderKey: kr.publicKey.rawRepresentation))
    let accept = try sign(
      .sessionAccept,
      encoded: body(
        SessionAcceptBody(
          helloHash: helloHash, publicKey: kr.publicKey.rawRepresentation,
          encapsulation: sender.encapsulatedKey)),
      by: SessionFleet.responder, audience: SessionFleet.initiator)
    return PendingSession(
      accept: accept, sessionID: hello.sessionID, initiator: SessionFleet.initiator,
      state: PendingSession.State(
        ephemeral: kr, sender: sender, helloHash: helloHash,
        acceptHash: try SignedObject(parsing: accept).contentHash,
        verifier: HandshakeVerifier(roster: roster, highestEpochSeen: 1, clock: clock),
        audience: SessionHandshake.audience))
  }

  /// A `finish` frame for `accept` that carries `finish`, sealed as the initiator would seal one.
  func finishFrame(answering accept: Data, to hello: SessionInitiator, carrying finish: Data) throws -> Data {
    try finishFrame(answering: accept, to: hello) { _ in finish }
  }

  /// A `finish` frame for `accept` carrying what `sign` makes of the transcript hash a genuine finish carries.
  func finishFrame(
    answering accept: Data, to hello: SessionInitiator, signing sign: (_ transcriptHash: Data) throws -> Data
  ) throws -> Data {
    let acceptObject = try SignedObject(parsing: accept)
    let body = try JSONDecoder().decode(SessionAcceptBody.self, from: acceptObject.body)
    let helloHash = hello.helloObject.contentHash
    var sender = try HPKE.Sender(
      recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: body.publicKey),
      ciphersuite: SealedBox.ciphersuite,
      info: Transcript.i2rInfo(helloHash: helloHash, acceptHash: acceptObject.contentHash))
    let transcript = Transcript.finishHash(
      helloHash: helloHash, acceptHash: acceptObject.contentHash, encapsulation: sender.encapsulatedKey)
    return try Frame.seal(
      sign(transcript), header: FrameHeader(type: .finish, sessionID: hello.sessionID, counter: 0),
      encapsulation: sender.encapsulatedKey, with: &sender)
  }
}

/// An accept body as JSON text: its three required members as the responder writes them, without its
/// `max_age_seconds`, then `extra`, each a member's text, such as `"advice":1`.
func acceptJSON(_ body: SessionAcceptBody, dropping dropped: Set<String> = [], extra: [String] = []) -> Data {
  let known = [
    ("hello_hash", body.helloHash), ("public_key", body.publicKey), ("encapsulation", body.encapsulation),
  ]
  let members = known.filter { !dropped.contains($0.0) }.map {
    #""\#($0.0)":"\#($0.1.base64EncodedString())""#
  }
  return Data("{\((members + extra).joined(separator: ","))}".utf8)
}

extension Data {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}

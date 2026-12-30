import CerebryteProtocol
import Crypto
import Foundation

/// The signed three-message handshake that opens a session (docs/spec/session.md, "Handshake").
public enum SessionHandshake {
  /// The audience of `session-hello` and `session-finish` in a session with the coordinator; a routed session's is
  /// its responder's roster id (``ResponderService``). A `session-accept` is addressed to the initiator's roster id.
  public static let audience = "coordinator"
  /// The longest each handshake message may live, and the lifetime each is signed with: like every request
  /// answered at once.
  public static let lifetime: Int64 = 120

  static let maximumLifetimes: [ObjectType: Int64] = [
    .sessionHello: lifetime, .sessionAccept: lifetime, .sessionFinish: lifetime,
  ]
}

/// The service a session is opened with (docs/spec/session.md, "Routed sessions"). Nothing on the wire names it: it
/// chooses the audience of the hello and the finish, and the permission the initiator requires of the accept's
/// signer.
public enum ResponderService: String, Sendable, CaseIterable {
  /// The coordinator's own sessions: audience `coordinator`, and a responder holding `node.route`.
  case coordinator
  /// A model gateway's: audience the responder's roster id, and a responder holding `node.model.serve`.
  case model

  /// What the initiator requires the responder to hold.
  public var permission: Permission {
    switch self {
    case .coordinator: .nodeRoute
    case .model: .nodeModelServe
    }
  }

  /// The audience of a hello and a finish for `responder`.
  func audience(for responder: String) -> String {
    switch self {
    case .coordinator: SessionHandshake.audience
    case .model: responder
    }
  }

  /// The refusal of an accept whose signer does not hold ``permission``.
  var notHeld: SessionRejection {
    switch self {
    case .coordinator: .responderNotRouting
    case .model: .responderNotServing
    }
  }
}

/// A service opened with a node the initiator names by its roster id: every ``ResponderService`` but the
/// coordinator's own, so a routed session cannot be asked for with the coordinator's service.
public enum RoutedService: String, Sendable, CaseIterable {
  /// ``ResponderService/model``.
  case model

  /// The service it opens.
  public var service: ResponderService {
    switch self {
    case .model: .model
    }
  }
}

/// The body of a `session-hello`: the responder it is for and the initiator's fresh X-Wing public key, Ki.
public struct SessionHelloBody: Codable, Equatable, Sendable {
  public var responder: String
  public var publicKey: Data

  public init(responder: String, publicKey: Data) {
    self.responder = responder
    self.publicKey = publicKey
  }

  enum CodingKeys: String, CodingKey {
    case responder
    case publicKey = "public_key"
  }
}

/// The body of a `session-accept`: the hello's content hash, the responder's fresh X-Wing public key, Kr, the HPKE
/// encapsulation to Ki that opens the responder-to-initiator context, and, from a responder that states it, the
/// session's maximum age.
public struct SessionAcceptBody: Codable, Equatable, Sendable {
  /// What `max_age_seconds` may be, when present: anything else is `malformed_body`.
  public static let maximumAgeRange: ClosedRange<Int64> = 1...86_400

  public var helloHash: Data
  public var publicKey: Data
  public var encapsulation: Data
  /// The longest the responder keeps the session open, in seconds: advisory, so nothing of the session's
  /// authentication, keys or authority depends on it (docs/spec/session.md, "The accept"). Nil when the responder
  /// states none, as one of an older release does; then the member is omitted, never `null`.
  public var maximumAgeSeconds: Int64?

  public init(helloHash: Data, publicKey: Data, encapsulation: Data, maximumAgeSeconds: Int64? = nil) {
    self.helloHash = helloHash
    self.publicKey = publicKey
    self.encapsulation = encapsulation
    self.maximumAgeSeconds = maximumAgeSeconds
  }

  /// The members the initiator reads; any other is advisory and ignored (docs/spec/session.md, "The accept").
  static let memberNames = Set(CodingKeys.allCases.map(\.stringValue))

  enum CodingKeys: String, CodingKey, CaseIterable {
    case helloHash = "hello_hash"
    case publicKey = "public_key"
    case encapsulation
    case maximumAgeSeconds = "max_age_seconds"
  }
}

/// The body of a `session-finish`: the transcript hash, over the hello's and the accept's content hashes.
public struct SessionFinishBody: Codable, Equatable, Sendable {
  public var transcriptHash: Data

  public init(transcriptHash: Data) { self.transcriptHash = transcriptHash }

  enum CodingKeys: String, CodingKey {
    case transcriptHash = "transcript_hash"
  }
}

/// A party to a session: its roster id and its identity key.
public struct SessionIdentity: Sendable {
  public let id: String
  public let key: any CompositeSigningKey

  public init(id: String, key: any CompositeSigningKey) {
    self.id = id
    self.key = key
  }
}

/// Why a handshake was refused or could not be made. ``reason`` is a stable string suitable as a metric label.
public enum SessionRejection: Error, Equatable, Sendable {
  /// A handshake message failed signed-object verification.
  case object(SignedObjectRejection)
  /// A handshake message is not signed by one roster identity's identity key alone: it carries a presence
  /// signature, which a session never carries, or another signer. The reason prekeys and checkpoints use.
  case signersNotAuthorized
  /// A handshake message's body is not strict I-JSON for its type.
  case body(StrictJSONBodyError)
  /// The hello names another responder, or the accept is signed by someone other than the responder named.
  case responderMismatch
  /// The accept's signer is not an active `node` holding `node.route` in the initiator's roster, for a session with
  /// the coordinator.
  case responderNotRouting
  /// The accept's signer is not an active `node` holding the serving permission of the service the initiator opened,
  /// `node.model.serve` for ``ResponderService/model``, in the initiator's roster. An initiator also refuses to open
  /// a routed service with a responder whose roster id is `coordinator`, before signing a hello: that hello's audience
  /// would be the coordinator's own.
  case responderNotServing
  /// The finish is signed by someone other than the hello's signer.
  case initiatorMismatch
  /// The accept carries another suite than the hello.
  case suiteMismatch
  /// The accept names another hello, or the finish another transcript.
  case transcriptMismatch
  /// Ki or Kr is not an X-Wing public key HPKE will encapsulate to.
  case invalidPublicKey
  /// An encapsulation HPKE refuses.
  case invalidEncapsulation
  /// The frame carrying the finish was refused.
  case frame(FrameRejection)
  /// The pending session was already finished or refused a finish, or the initiator already took an accept.
  case pendingEnded
  case keyGenerationFailed
  case signingFailed
  case sealingFailed

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .body(let error): error.rawValue
    case .signersNotAuthorized: "signers_not_authorized"
    case .responderMismatch: "responder_mismatch"
    case .responderNotRouting: "responder_not_routing"
    case .responderNotServing: "responder_not_serving"
    case .initiatorMismatch: "initiator_mismatch"
    case .suiteMismatch: "suite_mismatch"
    case .transcriptMismatch: "transcript_mismatch"
    case .invalidPublicKey: "invalid_public_key"
    case .invalidEncapsulation: "invalid_encapsulation"
    case .frame(let rejection): rejection.rawValue
    case .pendingEnded: "pending_ended"
    case .keyGenerationFailed: "key_generation_failed"
    case .signingFailed: "signing_failed"
    case .sealingFailed: "sealing_failed"
    }
  }
}

/// What the two contexts and the finish are bound to (docs/spec/session.md, "Transcript"). The hashes are content
/// hashes, never over signature bytes.
package enum Transcript {
  static let r2iLabel = "cerebryte/v1/session/r2i"
  static let i2rLabel = "cerebryte/v1/session/i2r"

  /// HPKE `info` of the responder-to-initiator context: `short(label) || hello hash || SHA-256(Kr)`.
  static func r2iInfo(helloHash: Data, responderKey: Data) -> Data {
    var writer = ByteWriter()
    writer.appendShort(Data(r2iLabel.utf8))
    writer.append(helloHash)
    writer.append(Data(SHA256.hash(data: responderKey)))
    return writer.bytes
  }

  /// HPKE `info` of the initiator-to-responder context: `short(label) || hello hash || accept hash`.
  static func i2rInfo(helloHash: Data, acceptHash: Data) -> Data {
    var writer = ByteWriter()
    writer.appendShort(Data(i2rLabel.utf8))
    writer.append(helloHash)
    writer.append(acceptHash)
    return writer.bytes
  }

  /// The session id: the first 16 bytes of the hello's content hash. The hash covers the signer, so no other
  /// identity can sign a hello of the same session id, as it could reuse another signer's unique id.
  package static func sessionID(of hello: SignedObject) -> SessionID {
    SessionID(prefixOf: hello.contentHash)
  }

  /// The finish's transcript hash: `SHA-256(hello hash || accept hash || SHA-256(encapsulation))`, where the
  /// encapsulation is the finish frame's, which opens the initiator-to-responder context. Signing it ties that
  /// context to the initiator's identity as the accept ties the other to the responder's.
  static func finishHash(helloHash: Data, acceptHash: Data, encapsulation: Data) -> Data {
    var transcript = helloHash
    transcript.append(acceptHash)
    transcript.append(Data(SHA256.hash(data: encapsulation)))
    return Data(SHA256.hash(data: transcript))
  }
}

/// A fresh X-Wing key, Ki or Kr: software-held, in memory, and dropped once its context is made.
func generateEphemeralKey() throws(SessionRejection) -> XWingMLKEM768X25519.PrivateKey {
  do {
    return try XWingMLKEM768X25519.PrivateKey.generate()
  } catch {
    throw .keyGenerationFailed
  }
}

/// `publicKey` as an X-Wing key HPKE will encapsulate to: the check a prekey's key passes.
func sealableKey(_ publicKey: Data) throws(SessionRejection) -> XWingMLKEM768X25519.PublicKey {
  do {
    return try PrekeyBody(publicKey: publicKey).sealablePublicKey()
  } catch {
    throw .invalidPublicKey
  }
}

/// Checks handshake messages against one party's roster with every check of docs/spec/signed-object.md.
struct HandshakeVerifier: Sendable {
  let roster: VerifiedRoster
  let highestEpochSeen: UInt64
  let clock: any VerifyingClock

  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters. The roster's own epoch is a floor under
  ///   it.
  init(roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock) {
    self.roster = roster
    self.highestEpochSeen = max(highestEpochSeen, roster.document.epoch)
    self.clock = clock
  }

  func verifier(audience: String, replayStore: any ReplayStore) -> SignedObjectVerifier {
    verifier(audiences: [audience], replayStore: replayStore)
  }

  /// A verifier that answers to `audiences`, which may be none, so every object it checks is `wrong_audience`.
  func verifier(audiences: Set<String>, replayStore: any ReplayStore) -> SignedObjectVerifier {
    SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: audiences,
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: SessionHandshake.maximumLifetimes),
      clock: clock, replayStore: replayStore)
  }

  /// Every check except recording. Accepts and finishes are bound to a hello the responder recorded and to fresh
  /// keys, so they are checked against a store that holds nothing and are never recorded.
  func check(
    _ encoded: Data, as type: ObjectType, audience: String
  ) throws(SessionRejection) -> SignedObject {
    do {
      return try verifier(audience: audience, replayStore: InMemoryReplayStore()).check(
        encoded, expecting: type, signers: roster, highestEpochSeen: highestEpochSeen
      ).object
    } catch {
      throw .object(error)
    }
  }
}

extension SessionIdentity {
  /// Signs a handshake message by this identity's key, under its roster's version and epoch, for the handshake
  /// lifetime.
  func sign(
    _ type: ObjectType, body: some Encodable, audience: String, roster: VerifiedRoster,
    clock: any SigningClock,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws(SessionRejection) -> SignedObject {
    let issuedAt = wholeSeconds(clock.now())
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type,
      fleetID: roster.document.fleetID, uniqueID: uniqueID, issuedAt: issuedAt,
      expiresAt: issuedAt + SessionHandshake.lifetime, epoch: roster.document.epoch,
      rosterVersion: roster.rosterVersion, signer: .rosterKey(id), audience: audience)
    do {
      return try SignedObject.sign(
        header: header, body: JSONEncoder().encode(body), signers: [.identity(.rosterKey(id), key)])
    } catch {
      throw .signingFailed
    }
  }
}

func decodeBody<Body: Codable>(
  _ type: Body.Type, of object: SignedObject, unknownMembers: StrictJSONBody.UnknownMembers = .refused
) throws(SessionRejection) -> Body {
  do {
    return try StrictJSONBody.decode(type, from: object.body, unknownMembers: unknownMembers)
  } catch {
    throw .body(error)
  }
}

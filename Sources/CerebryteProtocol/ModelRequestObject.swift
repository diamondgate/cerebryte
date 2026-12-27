import Crypto
import Foundation

/// The `model-request` object (docs/spec/gateway.md, "The model request"): a device's signed request to a model
/// gateway, bound by its digest to the provider request it is sent with. It conveys what the device asks for, never
/// authority: the gateway evaluates the signer's `model.invoke` grant for the route once the request has verified.
public enum ModelRequestObject {
  /// Expiry minus issued-at, at most.
  public static let maximumLifetime: Int64 = 120
  /// `max_cost` at most, in millionths of a USD: the largest I-JSON integer.
  public static let maximumCost = RosterVerifier.maximumInteger
  /// Bytes of a start body, at most: a session frame's largest padded plaintext (docs/spec/session.md, "Frames"),
  /// so no start body larger can have come in one frame.
  public static let maximumStartSize = 4 << 20
  /// Bytes of `body_digest` once decoded, and of a start body's salt.
  static let digestCount = 32
  static let saltCount = 32

  private static let digestLabel = Data("cerebryte/v1/model-request/body".utf8)

  /// `SHA-256(short("cerebryte/v1/model-request/body") || salt || body)`: what `body_digest` carries for the provider
  /// request `body` sent with `salt`.
  public static func bodyDigest(salt: Data, body: Data) -> Data {
    var writer = ByteWriter()
    writer.appendShort(digestLabel)
    var hash = SHA256()
    hash.update(data: writer.bytes)
    hash.update(data: salt)
    hash.update(data: body)
    return Data(hash.finalize())
  }

  /// The body: strict I-JSON with exactly these members.
  public struct Body: Codable, Equatable, Sendable {
    /// A token without `*`, so it never reads as a grant's pattern.
    public var route: String
    /// ``ModelRequestObject/bodyDigest(salt:body:)`` as canonical standard base64 with padding: 44 characters.
    public var bodyDigest: String
    /// The most the request may cost, in millionths of a USD: 0 to ``ModelRequestObject/maximumCost``.
    public var maxCost: Int64

    public init(route: String, bodyDigest: String, maxCost: Int64) {
      self.route = route
      self.bodyDigest = bodyDigest
      self.maxCost = maxCost
    }

    enum CodingKeys: String, CodingKey {
      case route
      case bodyDigest = "body_digest"
      case maxCost = "max_cost"
    }
  }
}

/// A start body (`application/vnd.cerebryte.model-start`): `long(SignedObject) || Salt || Body`, with a 32-byte salt
/// and the provider request as the rest. Parsing checks the framing only; ``ModelRequestVerifier`` checks the rest.
public struct ModelStart: Sendable {
  /// The `model-request` object, as received.
  public let object: Data
  public let salt: Data
  /// The provider's request, as received.
  public let body: Data

  /// The size first, then the object's length, then the salt. Bytes past the salt are the body, so a byte added
  /// after it changes the body, and the digest refuses it.
  public init(parsing data: Data) throws(ModelRequestRejection) {
    guard data.count <= ModelRequestObject.maximumStartSize else { throw .startTooLarge }
    var reader = ByteReader(data)
    guard let object = reader.readLong(), let salt = reader.read(count: ModelRequestObject.saltCount) else {
      throw .malformedStart
    }
    self.object = object
    self.salt = salt
    body = Data(data.dropFirst(reader.consumedCount))
  }
}

/// Why a start's model request was refused. ``reason`` is a stable string suitable as a metric label.
public enum ModelRequestRejection: Error, Equatable, Sendable {
  /// The start body is over ``ModelRequestObject/maximumStartSize``.
  case startTooLarge
  /// The start body's framing: its object's length runs past its end, or fewer than 32 bytes of salt follow.
  case malformedStart
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// The body is not strict I-JSON for a model request.
  case body(StrictJSONBodyError)
  /// The route is not a token or holds `*`, `max_cost` is out of range, or `body_digest` is not 32 bytes of canonical
  /// standard base64.
  case invalidBody
  /// `body_digest` is not the digest of the salt and provider request the start carries.
  case requestDigestMismatch
  /// The header signer is not the peer of the session that carried the start.
  case signerNotPeer
  /// The gateway's reservation for the start, in millionths of a USD, is over `max_cost`.
  case maxCostExceeded(reservation: UInt64)

  public var reason: String {
    switch self {
    case .startTooLarge: "body_too_large"
    case .malformedStart: "malformed_start"
    case .object(let rejection): rejection.rawValue
    case .body(let error): error.rawValue
    case .invalidBody: "invalid_body"
    case .requestDigestMismatch: "request_digest_mismatch"
    case .signerNotPeer: "signer_not_peer"
    case .maxCostExceeded: "max_cost_exceeded"
    }
  }
}

/// What a start's model request is: a request to start, or a resend of one the gateway has recorded.
public enum ModelRequestCheck: Sendable {
  /// Not recorded: the gateway may start it once it commits it (``ModelRequestVerifier/commit(_:reservation:)``).
  case new(CheckedModelRequest)
  /// Recorded: a resend, which the gateway answers with the first copy's outcome, or "in progress", and never
  /// starts.
  case `repeat`(RepeatedModelRequest)
}

/// A model request that passed verification and was recorded against replay: the gateway starts it.
public struct VerifiedModelRequest: Sendable {
  /// The signer's roster id: the session's peer.
  public let signer: String
  public let route: String
  /// In millionths of a USD.
  public let maxCost: Int64
  /// The provider's request, as received.
  public let body: Data
  /// The signed object as verified. With its signer, its unique id names the request. It holds no salt of the
  /// start's, so a journal that keeps it cannot confirm a guessed provider request.
  public let object: SignedObject
  /// Callers log it on every acceptance.
  public let acceptedUnderDevelopmentKey: Bool
}

/// A model request that passed every check but is not yet recorded against replay. Only the verifier that checked it
/// can commit it.
public struct CheckedModelRequest: Sendable {
  fileprivate let pending: VerifiedModelRequest
  fileprivate let checked: CheckedObject
  fileprivate let verifier: SignedObjectVerifier
  fileprivate let checkedBy: ModelRequestVerifierInstance

  public var route: String { pending.route }
  public var maxCost: Int64 { pending.maxCost }
  public var body: Data { pending.body }
  public var object: SignedObject { pending.object }

  /// Refuses a reservation, in millionths of a USD, over `max_cost`: ``ModelRequestRejection/maxCostExceeded(reservation:)``,
  /// naming the reservation. A reservation of exactly `max_cost` passes.
  public func checkReservation(_ reservation: UInt64) throws(ModelRequestRejection) {
    guard reservation <= UInt64(pending.maxCost) else { throw .maxCostExceeded(reservation: reservation) }
  }
}

/// A start whose model request the replay store holds, which passed every other check again. It carries no
/// provider request, so nothing can start it.
public struct RepeatedModelRequest: Sendable {
  /// The signer's roster id: the session's peer.
  public let signer: String
  /// With the signer, names the request.
  public let uniqueID: UUID
  /// ``SignedObject/contentHash`` of the copy received.
  public let contentHash: Data

  /// Whether it is an exact repeat of the request the gateway recorded under its signer and unique id, whose content
  /// hash its journal gives as `recorded` (nil when it holds none): refused as ``SignedObjectRejection/replayed``
  /// otherwise. Signature bytes are never compared, so a copy with other signature bytes is an exact repeat.
  public func confirm(againstRecorded recorded: Data?) throws(ModelRequestRejection) {
    guard recorded == contentHash else { throw .object(.replayed) }
  }
}

private final class ModelRequestVerifierInstance: Sendable {}

/// Verifies the model request a start body carries, for the gateway whose roster id is ``gatewayID``
/// (docs/spec/gateway.md, "Verification"), in this order: the start body's framing; the signed object's step 1,
/// its signatures; the body; the digest; the signed object's steps 2 and 3, freshness, replay and the signer's
/// standing; then the signer against the session's peer. A copy the replay store holds is checked again as a repeat.
public struct ModelRequestVerifier: Sendable {
  /// The audience every request must name.
  public let gatewayID: String
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let instance = ModelRequestVerifierInstance()

  public init(gatewayID: String, clock: any VerifyingClock, replayStore: any ReplayStore) {
    self.gatewayID = gatewayID
    self.clock = clock
    self.replayStore = replayStore
  }

  /// Every check of the start body `start`, received in a session whose peer is the roster id `peer`, against
  /// `current`, recording nothing.
  ///
  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  public func check(
    _ start: Data, peer: String, current: VerifiedRoster, highestEpochSeen: UInt64
  ) throws(ModelRequestRejection) -> ModelRequestCheck {
    let parsed = try ModelStart(parsing: start)
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: current.document.fleetID, audiences: [gatewayID],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [.modelRequest: ModelRequestObject.maximumLifetime]),
      clock: clock, replayStore: replayStore)
    let signed: SignaturesVerified
    do {
      signed = try verifier.checkSignatures(
        parsed.object, expecting: .modelRequest, signers: current, presenceMayBeAnotherSigner: false)
    } catch {
      throw .object(error)
    }
    let body = try Self.decode(signed.object.body)
    guard ModelRequestObject.bodyDigest(salt: parsed.salt, body: parsed.body) == body.digest else {
      throw .requestDigestMismatch
    }
    let checked: CheckedObject
    do {
      checked = try verifier.checkFreshness(signed, signers: current, highestEpochSeen: highestEpochSeen)
    } catch .replayed {
      let repeated: CheckedObject
      do {
        repeated = try verifier.checkFreshness(
          signed, signers: current, highestEpochSeen: highestEpochSeen, replay: .recorded)
      } catch {
        throw .object(error)
      }
      let signer = try Self.signer(of: repeated.object.header, peer: peer)
      return .repeat(
        RepeatedModelRequest(
          signer: signer, uniqueID: repeated.object.header.uniqueID, contentHash: repeated.object.contentHash)
      )
    } catch {
      throw .object(error)
    }
    let signer = try Self.signer(of: checked.object.header, peer: peer)
    return .new(
      CheckedModelRequest(
        pending: VerifiedModelRequest(
          signer: signer, route: body.decoded.route, maxCost: body.decoded.maxCost, body: parsed.body,
          object: checked.object, acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey),
        checked: checked, verifier: verifier, checkedBy: instance))
  }

  /// Checks `reservation` against `max_cost` (``CheckedModelRequest/checkReservation(_:)``), then records the request
  /// against replay in the verifier's replay store. A request refused for its reservation records nothing.
  public func commit(
    _ checked: CheckedModelRequest, reservation: UInt64
  ) throws(ModelRequestRejection) -> VerifiedModelRequest {
    try commit(checked, reservation: reservation) { key, retainUntil, now in
      try replayStore.insert(key, retainUntil: retainUntil, at: now)
    }
  }

  /// ``commit(_:reservation:)``, recording through `insert` inside the caller's transaction, which also holds the
  /// reservation and the journal's record of the request. Package-internal for the reason
  /// ``SignedObjectVerifier/commit(_:recording:)`` is. A copy committed first refuses this one as
  /// ``SignedObjectRejection/replayed``: checked again, it is a repeat.
  package func commit(
    _ checked: CheckedModelRequest, reservation: UInt64,
    recording insert: (ReplayKey, _ retainUntil: Date, _ now: Date) throws -> Bool
  ) throws(ModelRequestRejection) -> VerifiedModelRequest {
    guard checked.checkedBy === instance else { throw .object(.checkedByAnotherVerifier) }
    try checked.checkReservation(reservation)
    do {
      _ = try checked.verifier.commit(checked.checked, recording: insert)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// The header signer's roster id when it is `peer`. A presence signer is the header signer already.
  private static func signer(of header: SignedObjectHeader, peer: String) throws(ModelRequestRejection)
    -> String
  {
    guard header.signer == .rosterKey(peer) else { throw .signerNotPeer }
    return peer
  }

  /// Strict I-JSON, then the route, `max_cost` and `body_digest`.
  private static func decode(
    _ encoded: Data
  ) throws(ModelRequestRejection) -> (decoded: ModelRequestObject.Body, digest: Data) {
    let body: ModelRequestObject.Body
    do {
      body = try StrictJSONBody.decode(ModelRequestObject.Body.self, from: encoded)
    } catch {
      throw .body(error)
    }
    guard Token.isValid(body.route), !body.route.utf8.contains(UInt8(ascii: "*")),
      (0...ModelRequestObject.maximumCost).contains(body.maxCost),
      let digest = Data(base64Encoded: body.bodyDigest), digest.count == ModelRequestObject.digestCount,
      digest.base64EncodedString() == body.bodyDigest
    else { throw .invalidBody }
    return (body, digest)
  }
}

import Crypto
import Foundation

/// Why a prekey was refused. ``reason`` is a stable string suitable as a metric label.
public enum PrekeyRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// Not one identity signature by a `node` identity of the roster.
  case signersNotAuthorized
  /// The body is not strict I-JSON for a prekey.
  case body(StrictJSONBodyError)
  /// `public_key` is not an X-Wing public key of 1216 bytes that a box can be sealed to.
  case invalidPublicKey

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .signersNotAuthorized: "signers_not_authorized"
    case .body(let error): error.rawValue
    case .invalidPublicKey: "invalid_public_key"
    }
  }
}

/// The body of a `prekey`: the X-Wing public key, base64.
public struct PrekeyBody: Codable, Equatable, Sendable {
  public var publicKey: Data

  public init(publicKey: Data) { self.publicKey = publicKey }

  enum CodingKeys: String, CodingKey {
    case publicKey = "public_key"
  }

  /// The X-Wing public key a box can be sealed to: 1216 bytes that re-encode to themselves and that HPKE will
  /// encapsulate to. The coordinator applies the same check to the prekeys it holds.
  package func sealablePublicKey() throws(PrekeyRejection) -> XWingMLKEM768X25519.PublicKey {
    guard publicKey.count == PrekeyPrivateKey.publicKeyCount,
      let parsed = try? XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey),
      parsed.rawRepresentation == publicKey, SealedBox.canSeal(to: parsed)
    else { throw .invalidPublicKey }
    return parsed
  }
}

/// A prekey that passed every check against a roster: a box may be sealed to it while it stays valid.
public struct VerifiedPrekey: Sendable {
  /// The roster id of the node that signed it.
  public let node: String
  /// The object's unique id, which a box names the prekey by.
  public let prekeyID: UUID
  /// Unix seconds.
  public var issuedAt: Int64 { header.issuedAt }
  /// Unix seconds.
  public var expiresAt: Int64 { header.expiresAt }
  /// The signed object exactly as verified.
  public let encoded: Data
  /// The content hash of the roster it was checked against.
  public let rosterContentHash: Data
  /// Logged by the caller on every acceptance.
  public let acceptedUnderDevelopmentKey: Bool
  /// What a box is sealed to.
  public let recipient: SealRecipient
  private let header: SignedObjectHeader

  init(
    node: String, header: SignedObjectHeader, encoded: Data, rosterContentHash: Data,
    acceptedUnderDevelopmentKey: Bool, recipient: SealRecipient
  ) {
    self.node = node
    prekeyID = header.uniqueID
    self.header = header
    self.encoded = encoded
    self.rosterContentHash = rosterContentHash
    self.acceptedUnderDevelopmentKey = acceptedUnderDevelopmentKey
    self.recipient = recipient
  }

  /// Whether a box may be sealed to it at `now`: within its validity, widened by the clock tolerance, as a check
  /// at receipt would find it.
  public func isValid(at now: Int64) -> Bool { header.validityRejection(at: now) == nil }
}

/// Checks the `prekey` objects a submitter reads before it seals to them (docs/spec/sealed-box.md, "Prekeys"),
/// against its own roster: every check of a signed object except replay, since a prekey is read many times; then a
/// `node` identity's identity signature alone; then the body. Nothing is recorded.
public struct PrekeyVerifier: Sendable {
  /// Expiry minus issued-at, at most: 48 hours. A node makes a new prekey every 24 hours, so it can miss one
  /// rotation and still be sealed to.
  public static let maximumLifetime: Int64 = 172_800

  public let roster: VerifiedRoster
  private let highestEpochSeen: UInt64
  private let verifier: SignedObjectVerifier

  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects. The roster's
  ///   own epoch is a floor under it, so a caller that passes a stale value cannot accept an older epoch.
  public init(roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock) {
    self.roster = roster
    self.highestEpochSeen = max(highestEpochSeen, roster.document.epoch)
    verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: roster.document.fleetID, audiences: [RosterVerifier.audience],
        minimumSuite: SignatureSuite(rawValue: roster.document.minimumSuite),
        maximumLifetimes: [.prekey: Self.maximumLifetime]),
      clock: clock, replayStore: UnconsultedReplayStore())
  }

  public func check(_ encoded: Data) throws(PrekeyRejection) -> VerifiedPrekey {
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .prekey, signers: roster, highestEpochSeen: highestEpochSeen,
        presenceMayBeAnotherSigner: false, replay: .notConsulted)
    } catch {
      throw .object(error)
    }
    let header = checked.object.header
    guard header.presenceSigner == nil, case .rosterKey(let node) = header.signer,
      roster.document.identities.first(where: { $0.id == node })?.kind == .node
    else { throw .signersNotAuthorized }
    let body: PrekeyBody
    do {
      body = try StrictJSONBody.decode(PrekeyBody.self, from: checked.object.body)
    } catch {
      throw .body(error)
    }
    let publicKey = try body.sealablePublicKey()
    return VerifiedPrekey(
      node: node, header: header, encoded: encoded, rosterContentHash: checked.rosterContentHash,
      acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey,
      recipient: SealRecipient(id: node, prekeyID: header.uniqueID, publicKey: publicKey))
  }
}

/// A submitter never asks a replay store about a prekey. This one refuses every call, so a check that did ask
/// would fail closed as `replay_store_unavailable`.
private struct UnconsultedReplayStore: ReplayStore {
  private struct Consulted: Error {}

  func contains(_ key: ReplayKey, at now: Date) throws -> Bool { throw Consulted() }

  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool { throw Consulted() }
}

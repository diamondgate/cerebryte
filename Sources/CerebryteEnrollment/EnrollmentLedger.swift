import Crypto
import Foundation

/// What an authority remembers between operations (docs/spec/enrollment.md, "Ledger"): each token's hash, grant and
/// expiry and whether it is spent, each request received under one, with its claim, each request refused, and the id
/// and expiry of each prekey published, until it is swept. Nothing in it is secret, and the authority's prekeys'
/// private keys are not in it.
///
/// Store it after every operation that changes it, before acting on the result, and give it to the next authority
/// that runs. A refused operation can change it too: a request refused once it proved it holds its token spends the
/// token, and wrong words count towards the request's refusal. So store it after every `receive` and `approve`,
/// whether it returns or throws. One stored ledger has one writer: two authorities each loading it could each spend
/// one token.
public struct EnrollmentLedger: Codable, Equatable, Sendable {
  struct Token: Codable, Equatable, Sendable {
    /// The token's public id: the first 16 bytes of its hash.
    let id: UUID
    let hash: Data
    let grant: EnrollmentGrant
    /// The version and content hash of the roster it was issued under, which the chain approval extends must hold.
    let rosterVersion: UInt64
    let rosterHash: Data
    /// Unix seconds: the last second the token may be used.
    let expiresAt: Int64
    var isOpen: Bool

    enum CodingKeys: String, CodingKey {
      case id, hash, grant
      case rosterVersion = "roster_version"
      case rosterHash = "roster_hash"
      case expiresAt = "expires_at"
      case isOpen = "open"
    }
  }

  enum RequestState: String, Codable, Sendable {
    case pending, approved, denied
    /// Refused after too many wrong attempts at the words.
    case refused
  }

  struct Request: Codable, Equatable, Sendable {
    let id: UUID
    let tokenID: UUID
    let claim: EnrollmentClaim
    let replacement: ReceivedEnrollment.Replacement?
    var state: RequestState
    /// Times wrong words were typed for it so far.
    var wrongAttempts: Int

    enum CodingKeys: String, CodingKey {
      case id
      case tokenID = "token_id"
      case claim, replacement, state
      case wrongAttempts = "wrong_attempts"
    }
  }

  /// An envelope refused, kept so that a router offering it again does not have it refused and recorded again. It is
  /// known by the SHA-256 of its exact bytes, never by the request id it names: another envelope under that id, such
  /// as junk sent first by someone who learned it, must not hide the device's own request.
  struct Refusal: Codable, Equatable, Sendable {
    let envelopeHash: Data
    /// Unix seconds: the last second it is kept, its token's expiry, or a token's lifetime after the refusal when the
    /// ledger held no token it names.
    let expiresAt: Int64

    init(envelopeHash: Data, expiresAt: Int64) {
      self.envelopeHash = envelopeHash
      self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
      case envelopeHash = "envelope_hash"
      case expiresAt = "expires_at"
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      envelopeHash = try container.decode(Data.self, forKey: .envelopeHash)
      guard envelopeHash.count == SHA256.byteCount else {
        throw DecodingError.dataCorruptedError(
          forKey: .envelopeHash, in: container, debugDescription: "not the SHA-256 of an envelope")
      }
      expiresAt = try container.decode(Int64.self, forKey: .expiresAt)
    }
  }

  /// A prekey this authority published or restored: a box sealed to it before its expiry asks for a key the authority
  /// is owed, so a refusal for not holding that key is the authority's, not the request's.
  struct PublishedPrekey: Codable, Equatable, Sendable {
    let id: UUID
    /// Unix seconds: the last second it opens a request.
    let expiresAt: Int64

    enum CodingKeys: String, CodingKey {
      case id
      case expiresAt = "expires_at"
    }
  }

  /// The version of the stored form. A ledger of another version is not loaded, but for one of
  /// ``versionBeforeRefusals``.
  static let version = 2
  /// The version stored before refusals and published prekeys were kept: loaded as keeping none.
  static let versionBeforeRefusals = 1

  var tokens: [Token]
  var requests: [Request]
  /// Oldest first.
  var refusals: [Refusal]
  var publishedPrekeys: [PublishedPrekey]

  public init() {
    tokens = []
    requests = []
    refusals = []
    publishedPrekeys = []
  }

  enum CodingKeys: String, CodingKey {
    case version, tokens, requests, refusals
    case publishedPrekeys = "published_prekeys"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Int.self, forKey: .version) {
    case Self.version:
      refusals = try container.decode([Refusal].self, forKey: .refusals)
      publishedPrekeys = try container.decode([PublishedPrekey].self, forKey: .publishedPrekeys)
    case Self.versionBeforeRefusals
    where !container.contains(.refusals) && !container.contains(.publishedPrekeys):
      refusals = []
      publishedPrekeys = []
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .version, in: container,
        debugDescription: "not an enrollment ledger of version \(Self.version), or of version "
          + "\(Self.versionBeforeRefusals) without refusals or published prekeys")
    }
    tokens = try container.decode([Token].self, forKey: .tokens)
    requests = try container.decode([Request].self, forKey: .requests)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(Self.version, forKey: .version)
    try container.encode(tokens, forKey: .tokens)
    try container.encode(requests, forKey: .requests)
    try container.encode(refusals, forKey: .refusals)
    try container.encode(publishedPrekeys, forKey: .publishedPrekeys)
  }

  /// Removes every token whose lifetime has passed at `now`, and the requests received under it, which can no
  /// longer be approved, every refusal past its expiry, which no router offers any more, and every published prekey
  /// past its expiry, which opens nothing. Returns how many tokens, requests and refusals were removed: a prekey is
  /// counted once, by the authority that held it.
  mutating func sweep(at now: Int64) -> Int {
    let before = tokens.count + requests.count + refusals.count
    tokens.removeAll { now > $0.expiresAt }
    let kept = Set(tokens.map(\.id))
    requests.removeAll { !kept.contains($0.tokenID) }
    refusals.removeAll { now > $0.expiresAt }
    publishedPrekeys.removeAll { now > $0.expiresAt }
    return before - tokens.count - requests.count - refusals.count
  }

  /// Records `id` as published until `expiresAt`, once.
  mutating func notePublished(_ id: UUID, expiresAt: Int64) {
    guard !publishedPrekeys.contains(where: { $0.id == id }) else { return }
    publishedPrekeys.append(PublishedPrekey(id: id, expiresAt: expiresAt))
  }
}

import Foundation

/// What an authority remembers between operations (docs/spec/enrollment.md, "Ledger"): each token's hash, grant and
/// expiry and whether it is spent, and each request received under one, with its claim, until it is swept. Nothing
/// in it is secret, and the authority's prekeys are not in it.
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

  /// The version of the stored form. A ledger of another version is not loaded.
  static let version = 1

  var tokens: [Token]
  var requests: [Request]

  public init() {
    tokens = []
    requests = []
  }

  enum CodingKeys: String, CodingKey {
    case version, tokens, requests
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard try container.decode(Int.self, forKey: .version) == Self.version else {
      throw DecodingError.dataCorruptedError(
        forKey: .version, in: container,
        debugDescription: "not an enrollment ledger of version \(Self.version)")
    }
    tokens = try container.decode([Token].self, forKey: .tokens)
    requests = try container.decode([Request].self, forKey: .requests)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(Self.version, forKey: .version)
    try container.encode(tokens, forKey: .tokens)
    try container.encode(requests, forKey: .requests)
  }

  /// Removes every token whose lifetime has passed at `now`, and the requests received under it, which can no
  /// longer be approved. Returns how many entries were removed.
  mutating func sweep(at now: Int64) -> Int {
    let before = tokens.count + requests.count
    tokens.removeAll { now > $0.expiresAt }
    let kept = Set(tokens.map(\.id))
    requests.removeAll { !kept.contains($0.tokenID) }
    return before - tokens.count - requests.count
  }
}

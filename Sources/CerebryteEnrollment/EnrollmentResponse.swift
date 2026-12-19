import CerebryteProtocol
import Foundation

/// The body of an `enrollment-response` (docs/spec/enrollment.md, "Response"): the request it answers, by id and by
/// the SHA-256 of its claim, and a box sealed to that request's reply key. A router reads the request id only.
public struct EnrollmentResponseBody: Codable, Equatable, Sendable {
  public internal(set) var requestID: UUID
  public internal(set) var requestHash: Data
  public internal(set) var sealed: Data

  init(requestID: UUID, requestHash: Data, sealed: Data) {
    self.requestID = requestID
    self.requestHash = requestHash
    self.sealed = sealed
  }

  enum CodingKeys: String, CodingKey {
    case requestID = "request_id"
    case requestHash = "request_hash"
    case sealed
  }
}

/// What the response box holds: the fleet trust the authority vouches for, the identity's id, the roster that adds
/// the identity, and a checkpoint naming it, each exactly as signed. The device catches up from version 1 to that
/// roster through the directory, so the response does not grow with the fleet's history.
struct EnrollmentResponsePlaintext: Codable, Equatable, Sendable {
  var trust: ResponseTrust
  var id: String
  var roster: Data
  var checkpoint: Data
}

/// A fleet trust as the response carries it: the members of `fleet-trust.json` except the fleet id, which the signed
/// header carries.
struct ResponseTrust: Codable, Equatable, Sendable {
  var mode: String
  var genesisAnchor: Anchor?
  var developmentKey: Data?

  struct Anchor: Codable, Equatable, Sendable {
    var vaultNode: String
    var vaultNodeKey: Data
    var console: String
    var consolePresenceKey: Data

    enum CodingKeys: String, CodingKey {
      case vaultNode = "vault_node"
      case vaultNodeKey = "vault_node_key"
      case console
      case consolePresenceKey = "console_presence_key"
    }
  }

  enum CodingKeys: String, CodingKey {
    case mode
    case genesisAnchor = "genesis_anchor"
    case developmentKey = "development_key"
  }

  /// Nil for a production trust with no genesis anchor, which no device could start a chain from.
  init?(_ trust: FleetTrust) {
    switch trust.rosters {
    case .insecureDevelopment(let key):
      mode = "development"
      developmentKey = key.rawRepresentation
    case .production(let anchor?):
      mode = "production"
      genesisAnchor = Anchor(
        vaultNode: anchor.vaultNode, vaultNodeKey: anchor.vaultNodeKey.rawRepresentation,
        console: anchor.console, consolePresenceKey: anchor.consolePresenceKey.rawRepresentation)
    case .production(nil):
      return nil
    }
  }
}

public enum EnrollmentResponse {
  public static let audience = AuthorityPrekey.audience
  /// Expiry minus issued-at, at most: the device fetches the response within the hour the coordinator keeps it.
  public static let maximumLifetime: Int64 = 3600
  /// The most an `enrollment-response` may be, in bytes: the authority sends none larger, and the device reads none
  /// larger. It carries one roster, at most 1 MiB, and a checkpoint, each base64-encoded twice (once in the box and
  /// once for the box), so it stays under 2 MiB whatever the fleet's history.
  public static let maximumCount = 4 * 1024 * 1024

  /// What the response box is bound to: the signed object that carries it.
  static func binding(fleetID: UUID, signer: SignerReference, uniqueID: UUID) -> SealBinding {
    SealBinding(purpose: .enrollmentResponse, fleetID: fleetID, signer: signer, uniqueID: uniqueID)
  }
}

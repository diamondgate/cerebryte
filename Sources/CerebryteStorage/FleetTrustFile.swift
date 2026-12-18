import CerebryteProtocol
import Foundation

/// `fleet-trust.json` in a node's state directory: its fleet id and what it trusts for its first roster
/// (docs/operations.md, "Fleet trust"). Public keys only. Owner-only like the rest of the state directory,
/// strict I-JSON, and read through the descriptor its checks were made on.
public enum FleetTrustFile {
  public static let name = "fleet-trust.json"
  static let sizeLimit = 64 * 1024

  public static func path(in stateDirectory: String) -> String { "\(stateDirectory)/\(name)" }

  public static func load(from stateDirectory: String) throws(FleetTrustFileError) -> FleetTrust {
    let path = path(in: stateDirectory)
    let contents: Data?
    do {
      contents = try OwnerOnlyPath.contents(of: path, limit: sizeLimit)
    } catch .io(path: _, errno: ENOENT) {
      throw .missing(path: path)
    } catch {
      throw .unsafe(error)
    }
    guard let contents else { throw .malformed(path: path, reason: "larger than \(sizeLimit) bytes") }
    do {
      return try decode(contents)
    } catch {
      throw .malformed(path: path, reason: error.description)
    }
  }

  /// Writes `trust` as a new `fleet-trust.json` in an owner-only state directory, as enrollment or development
  /// tooling does; an existing file is never replaced.
  public static func create(_ trust: FleetTrust, in stateDirectory: String) throws(FleetTrustFileError) {
    let path = path(in: stateDirectory)
    let contents: Data
    do {
      contents = try encode(trust)
    } catch {
      throw .malformed(path: path, reason: "\(error)")
    }
    do {
      try OwnerOnlyPath.checkDirectory(stateDirectory)
      try OwnerOnlyPath.writeNew(path, contents: contents)
    } catch {
      throw .unsafe(error)
    }
  }

  package static func encode(_ trust: FleetTrust) throws -> Data {
    var document = FleetTrustDocument(fleetID: trust.fleetID, mode: "development")
    switch trust.rosters {
    case .insecureDevelopment(let key):
      document.developmentKey = key.rawRepresentation
    case .production(let anchor):
      document.mode = "production"
      document.genesisAnchor = anchor.map {
        FleetTrustDocument.Anchor(
          vaultNode: $0.vaultNode, vaultNodeKey: $0.vaultNodeKey.rawRepresentation, console: $0.console,
          consolePresenceKey: $0.consolePresenceKey.rawRepresentation)
      }
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(document)
  }

  package static func decode(_ contents: Data) throws(FleetTrustDecodingError) -> FleetTrust {
    let document: FleetTrustDocument
    do {
      document = try StrictJSONBody.decode(FleetTrustDocument.self, from: contents)
    } catch {
      throw .body(error)
    }
    switch (document.mode, document.genesisAnchor, document.developmentKey) {
    case ("production", let anchor?, nil):
      return FleetTrust(
        fleetID: document.fleetID,
        rosters: .production(
          genesisAnchor: GenesisAnchor(
            vaultNode: anchor.vaultNode, vaultNodeKey: try key(anchor.vaultNodeKey, "vault_node_key"),
            console: anchor.console,
            consolePresenceKey: try key(anchor.consolePresenceKey, "console_presence_key"))))
    case ("development", nil, let developmentKey?):
      return FleetTrust(
        fleetID: document.fleetID,
        rosters: .insecureDevelopment(developmentKey: try key(developmentKey, "development_key")))
    default:
      throw .modeMismatch
    }
  }

  private static func key(_ bytes: Data, _ member: String) throws(FleetTrustDecodingError)
    -> CompositePublicKey
  {
    do {
      return try CompositePublicKey(rawRepresentation: bytes)
    } catch {
      throw .invalidKey(member)
    }
  }
}

public enum FleetTrustFileError: Error, Equatable, Sendable, CustomStringConvertible {
  /// A node does not start without knowing its fleet and genesis trust.
  case missing(path: String)
  /// Not an owner-only regular file reached without a symbolic link.
  case unsafe(StorageError)
  case malformed(path: String, reason: String)

  public var description: String {
    switch self {
    case .missing(let path): "\(path) is missing: a node needs its fleet trust to start"
    case .unsafe(let error): "fleet trust file refused: \(error)"
    case .malformed(let path, let reason): "\(path) is malformed: \(reason)"
    }
  }
}

package enum FleetTrustDecodingError: Error, Equatable, CustomStringConvertible {
  case body(StrictJSONBodyError)
  /// `mode` is neither `production` with `genesis_anchor` alone nor `development` with `development_key`
  /// alone.
  case modeMismatch
  case invalidKey(String)

  package var description: String {
    switch self {
    case .body(let error): error.rawValue
    case .modeMismatch:
      "mode must be production with genesis_anchor, or development with development_key"
    case .invalidKey(let member): "\(member) is not a composite public key"
    }
  }
}

private struct FleetTrustDocument: Codable {
  var fleetID: UUID
  var mode: String
  var genesisAnchor: Anchor? = nil
  var developmentKey: Data? = nil

  struct Anchor: Codable {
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
    case fleetID = "fleet_id"
    case mode
    case genesisAnchor = "genesis_anchor"
    case developmentKey = "development_key"
  }
}

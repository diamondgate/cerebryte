import CerebryteProtocol
import Crypto
import Foundation

/// Why a bundle was refused. Raw values are stable.
public enum EnrollmentBundleError: String, Error, Equatable, Sendable, CaseIterable {
  /// Not exactly the layout of docs/spec/enrollment.md, "Bundle".
  case invalidBundle = "invalid_bundle"
  /// A protocol version this engine does not accept: the current or the previous minor version.
  case unsupportedProtocolVersion = "unsupported_protocol_version"
}

/// What the operator carries from the authority to the device: one line of text holding the protocol version, the
/// fleet id, the SHA-256 of the authority's identity key, the token and an address hint
/// (docs/spec/enrollment.md, "Bundle"). It holds the token, so it is a secret until used.
public struct EnrollmentBundle: Sendable {
  static let scheme = "cerebryte-enroll"

  public let protocolVersion: ProtocolVersion
  public let fleetID: UUID
  /// SHA-256 of the authority's identity public key (RFC 10073 encoding).
  public let authorityKeyHash: Data
  public let token: EnrollmentToken
  /// Where the device sends its request: a token (printable ASCII, no spaces), such as `127.0.0.1:7600`.
  public let addressHint: String

  public init(
    fleetID: UUID, authorityKey: CompositePublicKey, token: EnrollmentToken, addressHint: String
  ) throws(EnrollmentBundleError) {
    guard Token.isValid(addressHint) else { throw .invalidBundle }
    protocolVersion = .current
    self.fleetID = fleetID
    authorityKeyHash = Self.authorityKeyHash(of: authorityKey.rawRepresentation)
    self.token = token
    self.addressHint = addressHint
  }

  /// Parses exactly: no surrounding whitespace, the lowercase fleet id, unpadded base64url of exact lengths, and a
  /// token as the address hint. Callers trim a line they read before parsing it.
  public init(parsing line: String) throws(EnrollmentBundleError) {
    let fields = line.split(separator: ":", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
    guard fields.count == 6, fields[0] == Self.scheme, let version = Self.version(fields[1]) else {
      throw .invalidBundle
    }
    let current = ProtocolVersion.current
    guard version.major == current.major, version.minor <= current.minor, version.minor >= current.minor - 1
    else { throw .unsupportedProtocolVersion }
    guard let fleetID = UUID(uuidString: fields[2]), fleetID.uuidString.lowercased() == fields[2],
      let hash = Base64URL.decode(fields[3]), hash.count == 32,
      let tokenBytes = Base64URL.decode(fields[4]), let token = EnrollmentToken(bytes: tokenBytes),
      Token.isValid(fields[5])
    else { throw .invalidBundle }
    protocolVersion = version
    self.fleetID = fleetID
    authorityKeyHash = hash
    self.token = token
    addressHint = fields[5]
  }

  /// `cerebryte-enroll:<major>.<minor>:<fleet id>:<key hash>:<token>:<address hint>`.
  public var line: String {
    [
      Self.scheme, "\(protocolVersion.major).\(protocolVersion.minor)", fleetID.uuidString.lowercased(),
      Base64URL.encode(authorityKeyHash), Base64URL.encode(token.bytes), addressHint,
    ].joined(separator: ":")
  }

  static func authorityKeyHash(of rawKey: Data) -> Data { Data(SHA256.hash(data: rawKey)) }

  /// `<major>.<minor>` in canonical decimal: digits only, no leading zeros.
  private static func version(_ text: String) -> ProtocolVersion? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    let numbers = parts.compactMap { part -> Int? in
      guard part.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let value = Int(part), String(value) == part
      else { return nil }
      return value
    }
    guard numbers.count == 2 else { return nil }
    return ProtocolVersion(major: numbers[0], minor: numbers[1])
  }
}

// Keeps the token out of logs, string interpolation and dump().
extension EnrollmentBundle: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "EnrollmentBundle(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Unpadded base64url (RFC 4648 §5). Decoding accepts only the encoding of the bytes it returns.
enum Base64URL {
  static func encode(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(
      of: "/", with: "_"
    )
    .replacingOccurrences(of: "=", with: "")
  }

  static func decode(_ text: String) -> Data? {
    guard text.utf8.allSatisfy(isAlphabet) else { return nil }
    let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
    guard let data = Data(base64Encoded: standard + padding), encode(data) == text else { return nil }
    return data
  }

  private static func isAlphabet(_ byte: UInt8) -> Bool {
    (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (0x30...0x39).contains(byte)
      || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
  }
}

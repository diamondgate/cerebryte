import CerebryteProtocol
import Crypto
import Foundation

/// A single-use enrollment token: 128 random bits from the system's cryptographically secure generator, valid for
/// ``lifetime`` seconds (docs/spec/enrollment.md, "Tokens"). It travels to the device only inside the bundle, and to
/// the authority only inside a sealed request. The authority keeps its ``hash`` and nothing else.
public struct EnrollmentToken: Sendable {
  public static let byteCount = 16
  /// Seconds from issue through which the token may be used.
  public static let lifetime: Int64 = 600
  static let hashContext = Data("cerebryte/v1/enrollment/token".utf8)

  let bytes: Data

  public init() { bytes = randomBytes(count: Self.byteCount) }

  init?(bytes: Data) {
    guard bytes.count == Self.byteCount else { return nil }
    self.bytes = Data(bytes)
  }

  /// `SHA-256(short("cerebryte/v1/enrollment/token") || token)`: what the authority keeps.
  public var hash: Data {
    var writer = ByteWriter()
    writer.appendShort(Self.hashContext)
    writer.append(bytes)
    return Data(SHA256.hash(data: writer.bytes))
  }

  /// The token's public id: the first 16 bytes of its ``hash``. The authority announces it, and the device names it
  /// when it sends its request, so a router can match the two without learning the token.
  public var id: UUID { UUID(enrollmentBytes: hash.prefix(16)) }
}

// Keeps the token out of logs, string interpolation and dump().
extension EnrollmentToken: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "EnrollmentToken(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What a token allows: the roster identity an approved request adds. The token binds all of it; approval may
/// narrow it, never widen it (docs/spec/enrollment.md, "Approval").
public struct EnrollmentGrant: Codable, Equatable, Sendable {
  public var kind: IdentityKind
  /// A new id: an id is never reused, so a replacement takes a new one and names the old in ``supersedes``.
  public var id: String
  public var owner: String
  public var deviceClass: String
  public var labels: [String]
  public var bindings: [RoleBinding]
  /// Required on a `node`, allowed on no other kind, as in the roster.
  public var capacityCaps: CapacityCaps?
  /// Unix seconds; the identity is valid through this second.
  public var expires: Int64?
  /// Whether the identity is named in the roster's `vault_nodes`.
  public var vaultNode: Bool
  /// The id this identity replaces: approval revokes it in the same roster version.
  public var supersedes: String?

  public init(
    kind: IdentityKind, id: String, owner: String, deviceClass: String, labels: [String] = [],
    bindings: [RoleBinding] = [], capacityCaps: CapacityCaps? = nil, expires: Int64? = nil,
    vaultNode: Bool = false, supersedes: String? = nil
  ) {
    self.kind = kind
    self.id = id
    self.owner = owner
    self.deviceClass = deviceClass
    self.labels = labels
    self.bindings = bindings
    self.capacityCaps = capacityCaps
    self.expires = expires
    self.vaultNode = vaultNode
    self.supersedes = supersedes
  }

  enum CodingKeys: String, CodingKey {
    case kind, id, owner
    case deviceClass = "device_class"
    case labels, bindings
    case capacityCaps = "capacity_caps"
    case expires
    case vaultNode = "vault_node"
    case supersedes
  }
}

extension EnrollmentGrant {
  /// The characters of a ``randomID()``: the digits and the lowercase letters but i, l, o and u, so that none is
  /// read as another.
  public static let randomIDAlphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
  /// 16 characters of 32: 80 bits, so that two ids drawn match only by a chance not worth weighing. The authority
  /// refuses an id a roster held (`id_reused`), so even a match cannot make two devices one.
  public static let randomIDLength = 16

  /// A new id that tells nothing about the device: ``randomIDLength`` characters, each drawn uniformly from
  /// ``randomIDAlphabet`` by the system's cryptographically secure generator. Session hellos carry roster ids in the
  /// clear, so whoever sees one, such as a relay, reads them (docs/spec/session.md).
  public static func randomID() -> String {
    var generator = SystemRandomNumberGenerator()
    return String(
      (0..<randomIDLength).map { _ in
        randomIDAlphabet[Int.random(in: randomIDAlphabet.indices, using: &generator)]
      })
  }
}

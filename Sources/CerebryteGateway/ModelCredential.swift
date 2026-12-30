import Darwin
import Synchronization

/// A model provider's credential, held in memory only while the gateway runs. It never describes or reflects its
/// value, so no log line, error, description or metric can carry it, nor its length.
///
/// ``clear()`` zeroes the one buffer it holds. That is all Swift lets the gateway clear: each copy made to send it,
/// a `String` for the header and the `URLRequest` and `URLSession` buffers that header goes through, and any copy
/// the decryption that read it made, are left to the allocator and cannot be zeroed from here.
public final class ModelCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  private let bytes: Mutex<[UInt8]>

  /// The longest credential the gateway holds.
  public static let maximumCount = 4096

  /// The credential `value` is, when it is 1 to ``maximumCount`` bytes of printable ASCII, `0x21` to `0x7E`, as
  /// every value a header may carry unchanged is; nil otherwise.
  public init?(_ value: some Collection<UInt8>) {
    guard (1...Self.maximumCount).contains(value.count), value.allSatisfy({ (0x21...0x7E).contains($0) })
    else {
      return nil
    }
    bytes = Mutex(Array(value))
  }

  deinit { clear() }

  /// Whether `other` holds the same value, compared without stopping at the first byte that differs. Both values are
  /// read under their locks, taken in one order whichever is asked, so neither escapes to be kept from ``clear()``.
  func isSameValue(as other: ModelCredential) -> Bool {
    guard other !== self else { return true }
    let (first, second) = ObjectIdentifier(self) < ObjectIdentifier(other) ? (self, other) : (other, self)
    return first.bytes.withLock { ours in
      second.bytes.withLock { theirs in
        guard ours.count == theirs.count else { return false }
        return zip(ours, theirs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
      }
    }
  }

  /// `body` given the value itself, never a copy of it, to seal it.
  func withValue<Result: Sendable>(_ body: ([UInt8]) throws -> Result) throws -> Result {
    try bytes.withLock { try body($0) }
  }

  /// The value as a header carries it: a copy that cannot be cleared.
  var headerValue: String { bytes.withLock { String(decoding: $0, as: UTF8.self) } }

  /// Zeroes the value held, which leaves it of no use: done as the gateway stops.
  package func clear() {
    bytes.withLock { bytes in
      bytes.withUnsafeMutableBytes { buffer in
        _ = memset_s(buffer.baseAddress, buffer.count, 0, buffer.count)
      }
    }
  }

  public var description: String { "ModelCredential" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}

/// Where the gateway's credential comes from: read once as it starts, and once more when the provider refuses it.
public protocol CredentialSource: Sendable {
  /// The credential as it stands now, read afresh.
  func read() throws(CredentialReadError) -> ModelCredential
}

/// Why no credential was read. Neither case, nor its detail, says anything of the value.
public enum CredentialReadError: Error, Equatable, Sendable, CustomStringConvertible {
  /// There is no credential to read.
  case missing
  /// The credential's files cannot be read, are not the gateway's, or do not open to a credential; `detail` names
  /// which, never what they hold.
  case unreadable(detail: String)

  /// The token `gateway_start_refused` logs.
  public var reason: String {
    switch self {
    case .missing: "credential_missing"
    case .unreadable: "credential_unreadable"
    }
  }

  public var description: String {
    switch self {
    case .missing: "\(reason): set one with cerebryte-gateway credential set"
    case .unreadable(let detail): "\(reason): \(detail)"
    }
  }
}

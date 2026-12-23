import Foundation

/// A session's id: the first 16 bytes of its hello's content hash (docs/spec/session.md, "Handshake"). Opaque
/// bytes, not a UUID, since a hash prefix carries no version or variant. Its one text form is 32 lowercase hex
/// digits, so each id has a single spelling as a log field or a key.
public struct SessionID: Hashable, Sendable, CustomStringConvertible {
  public static let count = 16

  public let bytes: Data

  /// Nil unless `bytes` is exactly 16 bytes.
  public init?(bytes: Data) {
    guard bytes.count == Self.count else { return nil }
    self.bytes = Data(bytes)
  }

  /// Nil unless `text` is 32 lowercase hex digits.
  public init?(_ text: String) {
    let digits = Array(text.utf8)
    guard digits.count == 2 * Self.count else { return nil }
    var bytes = Data(capacity: Self.count)
    for index in stride(from: 0, to: digits.count, by: 2) {
      guard let high = Self.value(of: digits[index]), let low = Self.value(of: digits[index + 1]) else {
        return nil
      }
      bytes.append(high << 4 | low)
    }
    self.bytes = bytes
  }

  /// The first 16 bytes of `hash`, which callers pass whole: a SHA-256 digest.
  package init(prefixOf hash: Data) {
    bytes = Data(hash.prefix(Self.count))
  }

  public var description: String {
    String(
      decoding: bytes.flatMap { [Self.digits[Int($0 >> 4)], Self.digits[Int($0 & 0x0F)]] }, as: UTF8.self)
  }

  private static let digits = Array("0123456789abcdef".utf8)

  private static func value(of digit: UInt8) -> UInt8? {
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
    default: nil
    }
  }
}

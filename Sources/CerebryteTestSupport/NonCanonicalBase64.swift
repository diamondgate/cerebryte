import Foundation

/// Ways of writing bytes in base64 that are not the canonical base64 a signed JSON body's byte members use
/// (docs/spec/signed-object.md, "Conventions"), so a verifier refuses each.
public enum NonCanonicalBase64: String, CaseIterable, Sendable {
  /// An unused bit of the last character set, as `AR==` for the byte 1: a decoder that ignores those bits reads the
  /// same bytes.
  case unusedBitsSet = "unused-bits-set"
  /// Without its `=` padding.
  case unpadded
  /// With a line break before the last four characters: whitespace inside the text.
  case lineBreak = "line-break"
  /// In the URL-safe alphabet, `-` and `_` for `+` and `/`.
  case urlSafe = "url-safe"

  private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

  /// `bytes` spelled this way. Nil when there is no such spelling: a count that is a multiple of 3 leaves no unused
  /// bits and no padding, and a canonical text with neither `+` nor `/` has nothing to write URL-safe.
  public func spelling(of bytes: Data) -> String? {
    let canonical = bytes.base64EncodedString()
    let padding = canonical.reversed().prefix { $0 == "=" }.count
    switch self {
    case .unusedBitsSet:
      // One `=` leaves the last character 2 unused bits, two leave it 4; the lowest is zero in canonical text.
      var characters = Array(canonical)
      let last = characters.count - padding - 1
      guard padding > 0, let value = Self.alphabet.firstIndex(of: characters[last]) else { return nil }
      characters[last] = Self.alphabet[value | 1]
      return String(characters)
    case .unpadded:
      return padding > 0 ? String(canonical.dropLast(padding)) : nil
    case .lineBreak:
      return canonical.count > 4 ? canonical.dropLast(4) + "\n" + canonical.suffix(4) : nil
    case .urlSafe:
      let urlSafe = canonical.replacingOccurrences(of: "+", with: "-").replacingOccurrences(
        of: "/", with: "_")
      return urlSafe == canonical ? nil : urlSafe
    }
  }
}

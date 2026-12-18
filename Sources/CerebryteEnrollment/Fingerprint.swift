import CerebryteProtocol
import Crypto
import Foundation

/// The words the device shows and the authority's operator compares (docs/spec/enrollment.md, "Fingerprint"): twelve
/// BIP-39 English words, in four groups of three, from SHA-256 of the authority's keys and the device's identity and
/// keys. The operator compares all twelve and types the last two groups into the authority. The words are secret
/// until approval, so they are kept out of logs, string interpolation and dump().
public struct EnrollmentFingerprint: Equatable, Sendable {
  static let context = "cerebryte/v1/enrollment/fingerprint"
  static let wordCount = 12
  static let bitsPerWord = 11
  /// The words the operator types: the last two groups, 66 bits.
  public static let typedWordCount = 6

  public let words: [String]

  /// The first 132 bits of SHA-256(`input`), eleven at a time, most significant first, as word indices.
  init(input: Data) {
    let digest = Array(SHA256.hash(data: input))
    words = (0..<Self.wordCount).map { word in
      let index = (0..<Self.bitsPerWord).reduce(0) { index, offset in
        let bit = word * Self.bitsPerWord + offset
        return index << 1 | Int(digest[bit / 8] >> (7 - bit % 8) & 1)
      }
      return FingerprintWords.english[index]
    }
  }

  public var groups: [[String]] {
    stride(from: 0, to: words.count, by: 3).map { Array(words[$0..<$0 + 3]) }
  }

  /// What the operator types at the authority: the last two groups.
  public var typedWords: [String] { Array(words.suffix(Self.typedWordCount)) }

  /// Whether `typed` is the last two groups: exactly their six words, in order, separated by any run of scalars with
  /// the Unicode White_Space property, with ASCII letters in either case.
  public func matchesTypedWords(_ typed: String) -> Bool {
    Self.matches(typed, typedWords)
  }

  /// Split by scalar, since a character is whitespace by its first scalar alone, so a space carrying a combining
  /// mark would vanish. Comparing UTF-8 bytes is hardening: the words are ASCII, and String equality is canonical
  /// equivalence, under which the Kelvin sign is the letter `K`.
  static func matches(_ typed: String, _ group: [String]) -> Bool {
    typed.unicodeScalars.split(whereSeparator: \.properties.isWhitespace).map(asciiLowercased)
      == group.map { Array($0.utf8) }
  }

  /// Folds only `A`–`Z`: Unicode case mapping would let a character such as the Kelvin sign stand for a letter.
  private static func asciiLowercased(_ word: Substring.UnicodeScalarView) -> [UInt8] {
    String(word).utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
  }

  /// The hashed input, in the byte layout of docs/spec/enrollment.md: the authority's keys, then the device's
  /// identity and keys. Not the reply key, the request id or the token, which the proofs and the box already bind.
  static func input(
    fleetID: UUID, authorityKey: Data, consolePresenceKey: Data?, kind: IdentityKind, id: String,
    identityKey: Data, presenceKey: Data?
  ) -> Data {
    var writer = ByteWriter()
    writer.appendShort(Data(context.utf8))
    writer.append(fleetID.enrollmentBytes)
    writer.appendLong(authorityKey)
    appendOptional(consolePresenceKey, to: &writer)
    writer.appendShort(Data(kind.rawValue.utf8))
    writer.appendShort(Data(id.utf8))
    writer.appendLong(identityKey)
    appendOptional(presenceKey, to: &writer)
    return writer.bytes
  }

  private static func appendOptional(_ key: Data?, to writer: inout ByteWriter) {
    guard let key else {
      writer.append(UInt8(0))
      return
    }
    writer.append(UInt8(1))
    writer.appendLong(key)
  }
}

extension EnrollmentClaim {
  func fingerprintInput(authorityKey: CompositePublicKey, consolePresenceKey: CompositePublicKey?) -> Data {
    EnrollmentFingerprint.input(
      fleetID: fleetID, authorityKey: authorityKey.rawRepresentation,
      consolePresenceKey: consolePresenceKey?.rawRepresentation, kind: kind, id: id,
      identityKey: identityKey.publicKey, presenceKey: presenceKey?.publicKey)
  }

  /// The fingerprint of this claim to the authority with `authorityKey`, whose approving console presence-signs with
  /// `consolePresenceKey` (none under the development key).
  func fingerprint(authorityKey: CompositePublicKey, consolePresenceKey: CompositePublicKey?)
    -> EnrollmentFingerprint
  {
    EnrollmentFingerprint(
      input: fingerprintInput(authorityKey: authorityKey, consolePresenceKey: consolePresenceKey))
  }
}

extension PendingEnrollment {
  /// What the device shows the operator.
  public var fingerprint: EnrollmentFingerprint {
    claim.fingerprint(authorityKey: authority.identityKey, consolePresenceKey: authority.consolePresenceKey)
  }
}

extension EnrollmentFingerprint: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "EnrollmentFingerprint(redacted)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

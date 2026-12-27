import CerebryteCore

/// A version by [SemVer 2.0.0](https://semver.org/spec/v2.0.0.html), compared by its precedence: a
/// pre-release sorts below its release, and build metadata is ignored, so two versions that differ only in it
/// are equal. Numbers have no size limit, so they are kept and compared as digits.
public struct SemanticVersion: Comparable, Sendable, CustomStringConvertible {
  /// ``CerebryteVersion/current``, which a roster must be able to name as its minimum: a token.
  public static let engine: SemanticVersion = {
    guard Token.isValid(CerebryteVersion.current), let version = SemanticVersion(CerebryteVersion.current)
    else {
      preconditionFailure("CerebryteVersion.current is not a SemVer 2.0.0 version of at most 255 bytes")
    }
    return version
  }()

  /// The text parsed, build metadata included.
  public let description: String
  private let core: [[UInt8]]
  private let preRelease: [[UInt8]]

  public init?(_ text: String) {
    // On bytes: a character may join a delimiter to a combining mark that follows it.
    let build = Array(text.utf8).split(
      separator: UInt8(ascii: "+"), maxSplits: 1, omittingEmptySubsequences: false)
    let parts = build[0].split(separator: UInt8(ascii: "-"), maxSplits: 1, omittingEmptySubsequences: false)
    let core = Self.identifiers(parts[0])
    let preRelease = parts.count == 2 ? Self.identifiers(parts[1]) : []
    guard core.count == 3, core.allSatisfy({ Self.isNumber($0) && Self.hasNoLeadingZero($0) }),
      preRelease.allSatisfy({ Self.isIdentifier($0) && (!Self.isNumber($0) || Self.hasNoLeadingZero($0)) }),
      build.count == 1 || Self.identifiers(build[1]).allSatisfy(Self.isIdentifier)
    else { return nil }
    self.description = text
    self.core = core
    self.preRelease = preRelease
  }

  public static func == (one: SemanticVersion, other: SemanticVersion) -> Bool {
    one.core == other.core && one.preRelease == other.preRelease
  }

  public static func < (one: SemanticVersion, other: SemanticVersion) -> Bool {
    if one.core != other.core { return one.core.lexicographicallyPrecedes(other.core, by: isLower) }
    // A release is above every pre-release of it; of two pre-releases, the one that runs out first is lower.
    if one.preRelease.isEmpty || other.preRelease.isEmpty { return !one.preRelease.isEmpty }
    return one.preRelease.lexicographicallyPrecedes(other.preRelease, by: isLower)
  }

  /// Numbers compare as numbers and sort below other identifiers, which compare in ASCII order. Without leading
  /// zeros, the longer of two numbers is the greater.
  private static func isLower(_ one: [UInt8], _ other: [UInt8]) -> Bool {
    switch (isNumber(one), isNumber(other)) {
    case (true, true) where one.count != other.count: one.count < other.count
    case (true, false): true
    case (false, true): false
    default: one.lexicographicallyPrecedes(other)
    }
  }

  private static func identifiers(_ bytes: ArraySlice<UInt8>) -> [[UInt8]] {
    bytes.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).map(Array.init)
  }

  private static func isIdentifier(_ bytes: [UInt8]) -> Bool {
    !bytes.isEmpty
      && bytes.allSatisfy { byte in
        isDigit(byte) || byte == UInt8(ascii: "-")
          || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
          || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
      }
  }

  private static func isNumber(_ bytes: [UInt8]) -> Bool { !bytes.isEmpty && bytes.allSatisfy(isDigit) }

  private static func hasNoLeadingZero(_ number: [UInt8]) -> Bool {
    number.count == 1 || number.first != UInt8(ascii: "0")
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }
}

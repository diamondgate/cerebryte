import CerebryteCore

/// A time server to measure the clock against: a host name or an IP address, and nothing else, so it can never be
/// taken for one of sntp's options, some of which set the clock.
public struct TimeServer: Equatable, Sendable, CustomStringConvertible {
  /// The server measured against when this Mac's own cannot be read: macOS's default.
  public static let standard = TimeServer(checked: "time.apple.com")

  public let host: String

  /// Nil unless `text` is 1 to 253 letters, digits, dots, hyphens and colons, starting with a letter, a digit or a
  /// colon.
  public init?(_ text: String) {
    guard (1...253).contains(text.utf8.count), let first = text.unicodeScalars.first,
      first == ":" || Self.isLetterOrDigit(first),
      text.unicodeScalars.allSatisfy({ Self.isLetterOrDigit($0) || ".-:".unicodeScalars.contains($0) })
    else { return nil }
    host = text
  }

  private init(checked host: String) { self.host = host }

  public var description: String { host }

  private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
    ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
  }

  /// The server `systemsetup -getnetworktimeserver` names, nil when it could not be run, refused, or named none
  /// that is a host name or an address. Of several, the first.
  static func systemsetup(_ output: String?) -> TimeServer? {
    let prefix = "network time server:"
    guard
      let line = output?.split(whereSeparator: \.isNewline).first(where: {
        $0.trimmingWhitespace.lowercased().hasPrefix(prefix)
      })
    else { return nil }
    let named = line.trimmingWhitespace.dropFirst(prefix.count)
    guard let first = named.split(whereSeparator: { $0 == "," || $0.isWhitespace }).first else { return nil }
    return TimeServer(String(first))
  }
}

/// What one sntp query measured: this Mac's clock less the server's, strictly within the bound either way, in
/// microseconds.
public struct ClockOffsetMeasurement: Equatable, Sendable {
  public let offsetMicroseconds: Int64
  public let boundMicroseconds: Int64

  public init(offsetMicroseconds: Int64, boundMicroseconds: Int64) {
    self.offsetMicroseconds = offsetMicroseconds
    self.boundMicroseconds = boundMicroseconds
  }

  /// The measurement sntp printed on success: `<offset> +/- <error> <host> <address>`, each in seconds. sntp's
  /// offset is the server's clock less this Mac's, the NTP offset, so it is turned around. Nil for any other answer.
  init?(sntp output: String) {
    for line in output.split(whereSeparator: \.isNewline).reversed() {
      let fields = line.split(whereSeparator: \.isWhitespace)
      guard fields.count >= 3, fields[1] == "+/-", let offset = Self.microseconds(fields[0]),
        let error = Self.microseconds(fields[2]), error >= 0
      else { continue }
      self.init(offsetMicroseconds: -offset, boundMicroseconds: error)
      return
    }
    return nil
  }

  /// The engine's reading of the measurement, which judges it against a limit as the coordinator judges a node's.
  var reading: ClockOffsetReading {
    ClockOffsetReading(
      lowestMicroseconds: offsetMicroseconds - boundMicroseconds,
      highestMicroseconds: offsetMicroseconds + boundMicroseconds)
  }

  /// Decimal seconds, signed or not, with 1 to 12 digits before the point and 1 to 6 after it, as microseconds:
  /// at most about 10^18, so the reading's sums cannot overflow.
  private static func microseconds(_ text: Substring) -> Int64? {
    var digits = text
    let negative = digits.first == "-"
    if digits.first == "-" || digits.first == "+" { digits = digits.dropFirst() }
    let parts = digits.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, (1...12).contains(parts[0].count), (1...6).contains(parts[1].count),
      parts.allSatisfy({ $0.allSatisfy { ("0"..."9").contains($0) } }),
      let whole = Int64(parts[0]),
      let fraction = Int64(parts[1] + String(repeating: "0", count: 6 - parts[1].count))
    else { return nil }
    let magnitude = whole * 1_000_000 + fraction
    return negative ? -magnitude : magnitude
  }
}

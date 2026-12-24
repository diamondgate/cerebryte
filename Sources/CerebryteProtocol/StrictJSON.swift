import Foundation

/// Checks JSON text against RFC 8259 and the I-JSON rule (RFC 7493 §2.3) that no object has two members with
/// the same name, without relying on any decoder's handling of duplicates (Foundation keeps the first, other
/// parsers the last). Signed bodies also have ASCII member names and integer numbers only: a decoder would
/// otherwise read `1.0` or `1e0` as the integer 1. It validates only; values are decoded separately from the
/// same bytes.
enum StrictJSON {
  /// A member of the top-level object: its name with escapes resolved, and the span of the scanned bytes from the
  /// name's opening quote to the end of its value, exactly as they stand, so `{` + spans joined by `,` + `}` is
  /// JSON text of those members alone.
  struct Member: Equatable {
    let name: [UInt8]
    let span: Range<Int>
  }

  enum Problem: Error, Equatable {
    /// Not JSON text: grammar, encoding (invalid UTF-8, unpaired surrogates, a byte-order mark) or nesting
    /// deeper than ``maximumDepth``.
    case malformed
    case duplicateMemberName
    /// A member name, after escapes are resolved, has a byte outside ASCII.
    case nonASCIIMemberName
    /// A number has a fraction or an exponent.
    case nonIntegerNumber
  }

  static let maximumDepth = 64

  /// Answers the top-level object's members in order, with spans into `[UInt8](data)`, or nil when the text is
  /// not an object.
  @discardableResult
  static func validate(_ data: Data) throws(Problem) -> [Member]? {
    var scanner = Scanner(bytes: [UInt8](data))
    scanner.skipWhitespace()
    try scanner.value(depth: 0)
    scanner.skipWhitespace()
    guard scanner.isAtEnd else { throw .malformed }
    return scanner.topLevelMembers
  }

  private struct Scanner {
    let bytes: [UInt8]
    var index = 0
    /// Set once the top-level value is an object; ``object(depth:)`` is at depth 1 there alone.
    var topLevelMembers: [Member]?

    init(bytes: [UInt8]) { self.bytes = bytes }

    var isAtEnd: Bool { index == bytes.count }

    private var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func skipWhitespace() {
      while let byte = current, [0x20, 0x09, 0x0A, 0x0D].contains(byte) { index += 1 }
    }

    mutating func value(depth: Int) throws(Problem) {
      guard let byte = current else { throw .malformed }
      switch byte {
      case UInt8(ascii: "{"): try object(depth: depth + 1)
      case UInt8(ascii: "["): try array(depth: depth + 1)
      case UInt8(ascii: "\""): _ = try string()
      case UInt8(ascii: "t"): try literal("true")
      case UInt8(ascii: "f"): try literal("false")
      case UInt8(ascii: "n"): try literal("null")
      case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): try number()
      default: throw .malformed
      }
    }

    private mutating func object(depth: Int) throws(Problem) {
      guard depth <= maximumDepth else { throw .malformed }
      index += 1
      if depth == 1 { topLevelMembers = [] }
      skipWhitespace()
      if current == UInt8(ascii: "}") {
        index += 1
        return
      }
      var names: Set<[UInt8]> = []
      while true {
        skipWhitespace()
        guard current == UInt8(ascii: "\"") else { throw .malformed }
        let start = index
        let name = try string()
        guard name.allSatisfy({ $0 < 0x80 }) else { throw .nonASCIIMemberName }
        guard names.insert(name).inserted else { throw .duplicateMemberName }
        skipWhitespace()
        try expect(UInt8(ascii: ":"))
        skipWhitespace()
        try value(depth: depth)
        if depth == 1 { topLevelMembers?.append(Member(name: name, span: start..<index)) }
        skipWhitespace()
        if current == UInt8(ascii: ",") {
          index += 1
          continue
        }
        try expect(UInt8(ascii: "}"))
        return
      }
    }

    private mutating func array(depth: Int) throws(Problem) {
      guard depth <= maximumDepth else { throw .malformed }
      index += 1
      skipWhitespace()
      if current == UInt8(ascii: "]") {
        index += 1
        return
      }
      while true {
        skipWhitespace()
        try value(depth: depth)
        skipWhitespace()
        if current == UInt8(ascii: ",") {
          index += 1
          continue
        }
        try expect(UInt8(ascii: "]"))
        return
      }
    }

    /// Returns the string's value as UTF-8, escapes resolved, so differently escaped names compare equal.
    private mutating func string() throws(Problem) -> [UInt8] {
      index += 1
      var value: [UInt8] = []
      while true {
        guard let byte = current, byte >= 0x20 else { throw .malformed }
        index += 1
        switch byte {
        case UInt8(ascii: "\""):
          guard String(validating: value, as: UTF8.self) != nil else { throw .malformed }
          return value
        case UInt8(ascii: "\\"):
          try escape(into: &value)
        default:
          value.append(byte)
        }
      }
    }

    private mutating func escape(into value: inout [UInt8]) throws(Problem) {
      guard let byte = current else { throw .malformed }
      index += 1
      let simple: [UInt8: UInt8] = [
        UInt8(ascii: "\""): 0x22, UInt8(ascii: "\\"): 0x5C, UInt8(ascii: "/"): 0x2F, UInt8(ascii: "b"): 0x08,
        UInt8(ascii: "f"): 0x0C, UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09,
      ]
      if let replacement = simple[byte] {
        value.append(replacement)
        return
      }
      guard byte == UInt8(ascii: "u") else { throw .malformed }
      var scalar = try hexUnit()
      if (0xD800...0xDBFF).contains(scalar) {
        guard current == UInt8(ascii: "\\") else { throw .malformed }
        index += 1
        guard current == UInt8(ascii: "u") else { throw .malformed }
        index += 1
        let low = try hexUnit()
        guard (0xDC00...0xDFFF).contains(low) else { throw .malformed }
        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
      }
      guard let unicodeScalar = Unicode.Scalar(scalar) else { throw .malformed }
      value.append(contentsOf: String(unicodeScalar).utf8)
    }

    private mutating func hexUnit() throws(Problem) -> UInt32 {
      var unit: UInt32 = 0
      for _ in 0..<4 {
        guard let byte = current, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else {
          throw .malformed
        }
        unit = unit << 4 | UInt32(digit)
        index += 1
      }
      return unit
    }

    /// -? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?
    private mutating func number() throws(Problem) {
      if current == UInt8(ascii: "-") { index += 1 }
      if current == UInt8(ascii: "0") {
        index += 1
      } else {
        guard digits() > 0 else { throw .malformed }
      }
      var isInteger = true
      if current == UInt8(ascii: ".") {
        index += 1
        guard digits() > 0 else { throw .malformed }
        isInteger = false
      }
      if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
        index += 1
        if current == UInt8(ascii: "+") || current == UInt8(ascii: "-") { index += 1 }
        guard digits() > 0 else { throw .malformed }
        isInteger = false
      }
      guard isInteger else { throw .nonIntegerNumber }
    }

    private mutating func digits() -> Int {
      let start = index
      while let byte = current, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { index += 1 }
      return index - start
    }

    private mutating func literal(_ word: String) throws(Problem) {
      for byte in word.utf8 { try expect(byte) }
    }

    private mutating func expect(_ byte: UInt8) throws(Problem) {
      guard current == byte else { throw .malformed }
      index += 1
    }
  }
}

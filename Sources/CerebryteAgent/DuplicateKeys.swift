import Foundation

/// Why a settings file's JSON was refused before decoding.
enum JSONRefusal: String, Error {
  case duplicateKey = "duplicate key"
  case tooDeep = "nested too deeply"
  case invalid = "not valid JSON"
}

/// Refuses JSON in which an object names a member twice. The decoder would silently keep one of the two, so a
/// rule or a route could differ from what its file appears to say.
///
/// Only the structure is read, strictly; the values are left for the decoder to check.
struct DuplicateKeyScan {
  private static let maxDepth = 64

  private let bytes: [UInt8]
  private var index = 0

  static func check(_ data: Data) throws(JSONRefusal) {
    // The decoder also reads UTF-16 and UTF-32, whose bytes this scan would not follow.
    guard String(validating: data, as: UTF8.self) != nil else { throw .invalid }
    var scan = DuplicateKeyScan(bytes: [UInt8](data))
    try scan.value(depth: 0)
    guard scan.next() == nil else { throw .invalid }
  }

  private mutating func value(depth: Int) throws(JSONRefusal) {
    guard depth < Self.maxDepth else { throw .tooDeep }
    switch next() {
    case UInt8(ascii: "{"): try object(depth: depth)
    case UInt8(ascii: "["): try array(depth: depth)
    case UInt8(ascii: "\""): _ = try string()
    default: try literal()
    }
  }

  private mutating func object(depth: Int) throws(JSONRefusal) {
    index += 1
    if consume("}") { return }
    var keys: Set<[UInt8]> = []
    repeat {
      guard next() == UInt8(ascii: "\"") else { throw .invalid }
      guard keys.insert(try unescaped(try string())).inserted else { throw .duplicateKey }
      guard consume(":") else { throw .invalid }
      try value(depth: depth + 1)
    } while consume(",")
    guard consume("}") else { throw .invalid }
  }

  private mutating func array(depth: Int) throws(JSONRefusal) {
    index += 1
    if consume("]") { return }
    repeat {
      try value(depth: depth + 1)
    } while consume(",")
    guard consume("]") else { throw .invalid }
  }

  /// The string literal starting here, its quotes included.
  private mutating func string() throws(JSONRefusal) -> ArraySlice<UInt8> {
    let start = index
    index += 1
    while index < bytes.count {
      switch bytes[index] {
      case UInt8(ascii: "\\"): index += 2
      case UInt8(ascii: "\""):
        index += 1
        return bytes[start..<index]
      default: index += 1
      }
    }
    throw .invalid
  }

  /// A number, `true`, `false` or `null`.
  private mutating func literal() throws(JSONRefusal) {
    let start = index
    while index < bytes.count, Self.isLiteral(bytes[index]) { index += 1 }
    guard index > start else { throw .invalid }
  }

  private static func isLiteral(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "."):
      true
    default: false
    }
  }

  /// The bytes of the string a literal stands for, unescaped as the decoder would, so that two keys are the same
  /// exactly when their scalars are.
  private func unescaped(_ literal: ArraySlice<UInt8>) throws(JSONRefusal) -> [UInt8] {
    guard literal.contains(UInt8(ascii: "\\")) else { return Array(literal.dropFirst().dropLast()) }
    guard let text = try? JSONDecoder().decode(String.self, from: Data(literal)) else { throw .invalid }
    return Array(text.utf8)
  }

  /// The next byte that is not whitespace, left unconsumed; nil at the end.
  private mutating func next() -> UInt8? {
    while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
    return index < bytes.count ? bytes[index] : nil
  }

  private mutating func consume(_ character: Unicode.Scalar) -> Bool {
    guard next() == UInt8(ascii: character) else { return false }
    index += 1
    return true
  }
}

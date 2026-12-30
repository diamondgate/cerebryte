import Foundation

/// Checks JSON text against RFC 8259 and the I-JSON rule (RFC 7493 §2.3) that no object has two members with
/// the same name, without relying on any decoder's handling of duplicates (Foundation keeps the first, other
/// parsers the last). Signed bodies also have ASCII member names and integer numbers only: a decoder would
/// otherwise read `1.0` or `1e0` as the integer 1. ``validate(_:)`` validates only, and a signed body's values are
/// decoded separately from the same bytes; ``view(_:)`` validates a provider's body and answers its value to be read
/// where it stands. Neither builds a value: the scan keeps only each open object's member names.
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
    /// A member name, after escapes are resolved, has a control byte, below `0x20` or `0x7F`.
    case controlInMemberName
  }

  /// The rules member names are held to, beyond being unique in their object.
  enum Names {
    /// ASCII: a signed body's.
    case ascii
    /// ASCII with no control byte, and unique in their object ignoring case: a provider's body's, so no two
    /// members can be read as one by a reader that folds case.
    case asciiPrintableIgnoringCase
    /// None: text already scanned under one of the others, read again.
    case unchecked
  }

  static let maximumDepth = 64

  /// Answers the top-level object's members in order, with spans into `[UInt8](data)`, or nil when the text is
  /// not an object.
  @discardableResult
  static func validate(_ data: Data) throws(Problem) -> [Member]? {
    var scanner = Scanner(bytes: [UInt8](data), integersOnly: true, names: .ascii)
    scanner.recordsTopLevelMembers = true
    try scanner.text()
    return scanner.topLevelMembers
  }

  /// The value `data` holds, once the whole text is scanned under the same rules but with numbers of any form and
  /// names under ``Names/asciiPrintableIgnoringCase``, to be read where it stands.
  static func view(_ data: Data) throws(Problem) -> StrictJSONView {
    let bytes = [UInt8](data)
    var scanner = Scanner(bytes: bytes, integersOnly: false, names: .asciiPrintableIgnoringCase)
    try scanner.text()
    var start = Scanner(bytes: bytes, integersOnly: false, names: .unchecked)
    start.skipWhitespace()
    return StrictJSONView(bytes: bytes, start: start.index)
  }

  fileprivate struct Scanner {
    let bytes: [UInt8]
    let integersOnly: Bool
    let names: Names
    var index = 0
    /// Whether ``topLevelMembers`` is kept: by ``StrictJSON/validate(_:)`` alone.
    var recordsTopLevelMembers = false
    /// Set once the top-level value is an object; ``object(depth:)`` is at depth 1 there alone.
    var topLevelMembers: [Member]?

    init(bytes: [UInt8], integersOnly: Bool, names: Names, at index: Int = 0) {
      self.bytes = bytes
      self.integersOnly = integersOnly
      self.names = names
      self.index = index
    }

    /// The whole text: one value, with whitespace around it only.
    mutating func text() throws(Problem) {
      skipWhitespace()
      try value(depth: 0)
      skipWhitespace()
      guard isAtEnd else { throw .malformed }
    }

    var isAtEnd: Bool { index == bytes.count }

    var current: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func skipWhitespace() {
      while index < bytes.count {
        switch bytes[index] {
        case 0x20, 0x09, 0x0A, 0x0D: index += 1
        default: return
        }
      }
    }

    /// Scans one value, nested at most ``maximumDepth`` below `depth`, keeping nothing of it.
    mutating func value(depth: Int) throws(Problem) {
      guard let byte = current else { throw .malformed }
      switch byte {
      case UInt8(ascii: "{"): try object(depth: depth + 1)
      case UInt8(ascii: "["): try array(depth: depth + 1)
      case UInt8(ascii: "\""): try string { _ in }
      case UInt8(ascii: "t"): try literal("true")
      case UInt8(ascii: "f"): try literal("false")
      case UInt8(ascii: "n"): try literal("null")
      case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): try number()
      default: throw .malformed
      }
    }

    private mutating func object(depth: Int) throws(Problem) {
      guard depth <= maximumDepth else { throw .malformed }
      let objectStart = index
      index += 1
      let records = depth == 1 && recordsTopLevelMembers
      if records { topLevelMembers = [] }
      skipWhitespace()
      if current == UInt8(ascii: "}") {
        index += 1
        return
      }
      var seen = Names.Seen(objectAt: objectStart)
      while true {
        skipWhitespace()
        guard current == UInt8(ascii: "\"") else { throw .malformed }
        let start = index
        // Only the top level's names are kept, by a signed body's scan; every other is checked where it stands.
        var name: [UInt8]?
        if records { name = try decodedString() } else { try string { _ in } }
        try seen.insert(nameAt: start, under: names, in: bytes)
        skipWhitespace()
        try expect(UInt8(ascii: ":"))
        skipWhitespace()
        try value(depth: depth)
        if let name { topLevelMembers?.append(Member(name: name, span: start..<index)) }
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

    /// Scans the string at ``index``, from its opening quote to past its closing one, checking it where it stands by
    /// RFC 8259: no raw byte below `0x20`, only the escapes it defines, a `\u` escape of a surrogate only as half of a
    /// pair, and valid UTF-8 (RFC 3629). Each byte of its value, escapes resolved, is given to `each` in order, and
    /// nothing of it is kept here, so a string no rule reads costs no memory.
    mutating func string(_ each: (UInt8) throws(Problem) -> Void) throws(Problem) {
      index += 1
      while true {
        guard let byte = current, byte >= 0x20 else { throw .malformed }
        switch byte {
        case UInt8(ascii: "\""):
          index += 1
          return
        case UInt8(ascii: "\\"):
          index += 1
          try escape(each)
        case ..<0x80:
          index += 1
          try each(byte)
        default:
          try scalar(each)
        }
      }
    }

    /// The string's value as UTF-8, escapes resolved, so differently escaped names compare equal.
    mutating func decodedString() throws(Problem) -> [UInt8] {
      var value: [UInt8] = []
      try string { value.append($0) }
      return value
    }

    /// ``decodedString()`` when the value is at most `limit` bytes; nil for a longer one, scanned but not kept.
    mutating func decodedString(atMost limit: Int) throws(Problem) -> [UInt8]? {
      var value: [UInt8] = []
      var longer = false
      try string { byte in
        if value.count < limit { value.append(byte) } else { longer = true }
      }
      return longer ? nil : value
    }

    /// One scalar of two to four bytes as written, once the standard library's parser takes it as UTF-8: no overlong
    /// form, no surrogate, nothing past U+10FFFF, and no sequence cut short. A sequence is whole before the next
    /// escape or quote, as an escape's bytes never continue one.
    private mutating func scalar(_ each: (UInt8) throws(Problem) -> Void) throws(Problem) {
      var input = bytes[index...].makeIterator()
      var parser = Unicode.UTF8.ForwardParser()
      guard case .valid(let encoded) = parser.parseScalar(from: &input) else { throw .malformed }
      for byte in encoded { try each(byte) }
      index += encoded.count
    }

    private mutating func escape(_ each: (UInt8) throws(Problem) -> Void) throws(Problem) {
      guard let byte = current else { throw .malformed }
      index += 1
      switch byte {
      case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return try each(byte)
      case UInt8(ascii: "b"): return try each(0x08)
      case UInt8(ascii: "f"): return try each(0x0C)
      case UInt8(ascii: "n"): return try each(0x0A)
      case UInt8(ascii: "r"): return try each(0x0D)
      case UInt8(ascii: "t"): return try each(0x09)
      case UInt8(ascii: "u"): break
      default: throw .malformed
      }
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
      guard let unicodeScalar = Unicode.Scalar(scalar), let encoded = UTF8.encode(unicodeScalar) else {
        throw .malformed
      }
      for unit in encoded { try each(unit) }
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

    /// -? (0 | [1-9][0-9]*) (. [0-9]+)? ([eE] [+-]? [0-9]+)?, as written.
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
      guard isInteger || !integersOnly else { throw .nonIntegerNumber }
    }

    private mutating func digits() -> Int {
      let start = index
      while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")) ~= bytes[index] { index += 1 }
      return index - start
    }

    private mutating func literal(_ word: String) throws(Problem) {
      for byte in word.utf8 { try expect(byte) }
    }

    mutating func expect(_ byte: UInt8) throws(Problem) {
      guard current == byte else { throw .malformed }
      index += 1
    }
  }
}

extension StrictJSON.Names {
  /// The names of one object seen so far, held to the rules. Only a hash of each is kept, under this process's
  /// seed, so an object of many names costs a word for each rather than a copy of each: a name whose hash was seen
  /// is compared with the names before it, by scanning the object again from its start, and is refused only when
  /// one of them is the same. A hash two names share by chance refuses neither.
  fileprivate struct Seen {
    private var hashes: Set<Int> = []
    private let objectStart: Int

    /// The names of the object whose `{` is at `objectStart`.
    init(objectAt objectStart: Int) { self.objectStart = objectStart }

    /// Holds the member name whose opening quote is at `start` in `bytes`, already scanned, to `rules`: read where it
    /// stands to hash it, and decoded only when its hash was seen, to be compared with the names before it.
    mutating func insert(nameAt start: Int, under rules: StrictJSON.Names, in bytes: [UInt8])
      throws(StrictJSON.Problem)
    {
      guard rules != .unchecked else { return }
      let folds = rules == .asciiPrintableIgnoringCase
      var hasher = Hasher()
      var (outsideASCII, control) = (false, false)
      var name = StrictJSON.Scanner(bytes: bytes, integersOnly: false, names: .unchecked, at: start)
      try name.string { byte in
        if byte >= 0x80 { outsideASCII = true }
        if byte < 0x20 || byte == 0x7F { control = true }
        hasher.combine(folds ? Self.folded(byte) : byte)
      }
      guard !outsideASCII else { throw .nonASCIIMemberName }
      guard !(folds && control) else { throw .controlInMemberName }
      guard !hashes.insert(hasher.finalize()).inserted else { return }
      var key: [UInt8] = []
      var again = StrictJSON.Scanner(bytes: bytes, integersOnly: false, names: .unchecked, at: start)
      try again.string { key.append(folds ? Self.folded($0) : $0) }
      guard try !isEarlier(key, before: start, folding: folds, in: bytes) else { throw .duplicateMemberName }
    }

    /// Whether a member before `end` has the name `key`, folded when `folding`: each name compared where it stands.
    private func isEarlier(_ key: [UInt8], before end: Int, folding: Bool, in bytes: [UInt8])
      throws(StrictJSON.Problem) -> Bool
    {
      var scanner = StrictJSON.Scanner(
        bytes: bytes, integersOnly: false, names: .unchecked, at: objectStart + 1)
      while true {
        scanner.skipWhitespace()
        guard scanner.index < end else { return false }
        var matched = 0
        var same = true
        try scanner.string { byte in
          if same, matched < key.count, (folding ? Self.folded(byte) : byte) == key[matched] {
            matched += 1
          } else {
            same = false
          }
        }
        if same && matched == key.count { return true }
        scanner.skipWhitespace()
        try scanner.expect(UInt8(ascii: ":"))
        scanner.skipWhitespace()
        try scanner.value(depth: 0)
        scanner.skipWhitespace()
        try scanner.expect(UInt8(ascii: ","))
      }
    }

    /// `byte` made small when it is an ASCII capital.
    private static func folded(_ byte: UInt8) -> UInt8 {
      (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte | 0x20 : byte
    }
  }
}
/// A value of JSON text ``StrictJSON`` scanned whole, read where it stands: nothing of it is decoded until asked
/// for, and reading a member or an element costs a scan of the bytes before it and no more memory than the value
/// asked for, so no reader is made to hold a value it does not read.
package struct StrictJSONView: Sendable {
  package enum Kind: Sendable {
    case object, array, string, number, bool, null
  }

  private let bytes: [UInt8]
  private let start: Int

  fileprivate init(bytes: [UInt8], start: Int) {
    self.bytes = bytes
    self.start = start
  }

  private func scanner(at index: Int) -> StrictJSON.Scanner {
    StrictJSON.Scanner(bytes: bytes, integersOnly: false, names: .unchecked, at: index)
  }

  package var kind: Kind {
    switch bytes[start] {
    case UInt8(ascii: "{"): .object
    case UInt8(ascii: "["): .array
    case UInt8(ascii: "\""): .string
    case UInt8(ascii: "t"), UInt8(ascii: "f"): .bool
    case UInt8(ascii: "n"): .null
    default: .number
    }
  }

  /// The longest member name ``members`` decodes: a longer one is given as nil, as no reader's rule names one.
  package static let longestName = 255

  /// A string's value as UTF-8, escapes resolved, when it is at most `limit` bytes: compared byte for byte, never as
  /// Swift strings, which compare canonically equivalent text equal. Nil for a longer string, which is not decoded,
  /// and for any other value.
  package func string(atMost limit: Int) -> [UInt8]? {
    guard kind == .string else { return nil }
    var scanner = scanner(at: start)
    return try? scanner.decodedString(atMost: limit)
  }

  /// Whether the value is a string whose value, escapes resolved, is `expected` byte for byte: compared where it
  /// stands, so nothing of it is decoded.
  package func isString(_ expected: some Sequence<UInt8>) -> Bool {
    guard kind == .string else { return false }
    var scanner = scanner(at: start)
    var wanted = expected.makeIterator()
    var same = true
    do {
      try scanner.string { byte in
        if same, wanted.next() != byte { same = false }
      }
    } catch {
      return false
    }
    return same && wanted.next() == nil
  }

  /// A number's text, as written; nil for any other value.
  package var number: String? {
    guard kind == .number else { return nil }
    var scanner = scanner(at: start)
    guard (try? scanner.value(depth: 0)) != nil else { return nil }
    return String(decoding: bytes[start..<scanner.index], as: UTF8.self)
  }

  /// A literal's value; nil for any other value.
  package var bool: Bool? {
    switch bytes[start] {
    case UInt8(ascii: "t"): true
    case UInt8(ascii: "f"): false
    default: nil
    }
  }

  /// An object's members in the order written, each read as it is reached; none for any other value.
  package var members: Members {
    Members(scanner: kind == .object ? scanner(at: start + 1) : nil, view: self)
  }

  /// An array's elements in order, each read as it is reached; none for any other value.
  package var elements: Elements {
    Elements(scanner: kind == .array ? scanner(at: start + 1) : nil, view: self)
  }

  /// The member of an object named `name`; nil when it has none, or is no object.
  package func member(_ name: String) -> StrictJSONView? {
    members.first { $0.name?.elementsEqual(name.utf8) == true }?.value
  }

  package struct Members: Sequence, IteratorProtocol {
    fileprivate var scanner: StrictJSON.Scanner?
    fileprivate let view: StrictJSONView

    /// The next member: its name as UTF-8, escapes resolved, or nil for a name longer than
    /// ``StrictJSONView/longestName``, which is not decoded; and its value.
    package mutating func next() -> (name: [UInt8]?, value: StrictJSONView)? {
      guard var scanner else { return nil }
      scanner.skipWhitespace()
      if scanner.current == UInt8(ascii: ",") { scanner.index += 1 }
      scanner.skipWhitespace()
      let name: [UInt8]?
      do {
        guard scanner.current == UInt8(ascii: "\"") else { throw StrictJSON.Problem.malformed }
        name = try scanner.decodedString(atMost: StrictJSONView.longestName)
      } catch {
        self.scanner = nil
        return nil
      }
      scanner.skipWhitespace()
      guard (try? scanner.expect(UInt8(ascii: ":"))) != nil else {
        self.scanner = nil
        return nil
      }
      scanner.skipWhitespace()
      let start = scanner.index
      guard (try? scanner.value(depth: 0)) != nil else {
        self.scanner = nil
        return nil
      }
      self.scanner = scanner
      return (name, StrictJSONView(bytes: view.bytes, start: start))
    }
  }

  package struct Elements: Sequence, IteratorProtocol {
    fileprivate var scanner: StrictJSON.Scanner?
    fileprivate let view: StrictJSONView

    package mutating func next() -> StrictJSONView? {
      guard var scanner else { return nil }
      scanner.skipWhitespace()
      if scanner.current == UInt8(ascii: ",") { scanner.index += 1 }
      scanner.skipWhitespace()
      let start = scanner.index
      guard scanner.current != UInt8(ascii: "]"), (try? scanner.value(depth: 0)) != nil else {
        self.scanner = nil
        return nil
      }
      self.scanner = scanner
      return StrictJSONView(bytes: view.bytes, start: start)
    }
  }
}

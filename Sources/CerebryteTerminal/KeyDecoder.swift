/// Turns the bytes a raw-mode terminal sends into keys. A sequence may be split across any number of feeds.
public struct KeyDecoder: Sendable {
  /// The most UTF-8 bytes one paste delivers. The rest of a longer paste is discarded.
  public static let maximumPasteBytes = 65_536

  private enum State: Sendable {
    case ground
    case escape
    case controlSequence(parameters: [UInt8])
    case singleShift
    case linuxFunctionKey
    case utf8([UInt8], length: Int)
    case paste(matchedEndBytes: Int)
  }

  private static let escapeByte: UInt8 = 0x1B
  private static let pasteEnd = Array("\u{1B}[201~".utf8)
  /// Longer than any recognized sequence, so a sequence cut off here never matches one.
  private static let maximumParameterBytes = 16
  /// Kept past the limit so that the character straddling it is seen to straddle it, even when the last
  /// UTF-8 scalar kept is itself incomplete.
  private static let pasteOverrunBytes = 4

  private var state = State.ground
  private var pasted: [UInt8] = []
  private var pasteFollowsCarriageReturn = false

  public init() {}

  public mutating func feed(_ bytes: [UInt8]) -> [Key] {
    var keys: [Key] = []
    for byte in bytes {
      consume(byte, into: &keys)
    }
    return keys
  }

  /// Whether a bracketed paste has started and its end marker has not arrived.
  public var isPasting: Bool {
    if case .paste = state { true } else { false }
  }

  /// Settles an ESC that nothing followed. Call it once input has been quiet for 50 ms: a lone ESC becomes
  /// `.escape`, and an unfinished escape sequence is abandoned. A paste in progress is left alone.
  public mutating func flushPendingEscape() -> [Key] {
    switch state {
    case .escape:
      state = .ground
      return [.escape]
    case .controlSequence, .singleShift, .linuxFunctionKey:
      state = .ground
      return []
    case .ground, .utf8, .paste:
      return []
    }
  }

  /// Delivers a paste as it stands, so that a lost end marker cannot swallow all later input. Call it once input has
  /// been quiet for 1 s while `isPasting`: the wait is longer than for an ESC so that a paste stalled on a slow link
  /// is not split into typed keys. A paste with no text yields no key.
  public mutating func endUnterminatedPaste() -> [Key] {
    guard case .paste(let matched) = state else { return [] }
    keep(Self.pasteEnd[..<matched])
    let isEmpty = pasted.isEmpty
    let paste = finishPaste()
    return isEmpty ? [] : [paste]
  }

  private mutating func consume(_ byte: UInt8, into keys: inout [Key]) {
    switch state {
    case .ground: consumeGround(byte, into: &keys)
    case .escape: consumeEscaped(byte, into: &keys)
    case .controlSequence(let parameters): consumeControlSequence(byte, after: parameters, into: &keys)
    case .singleShift: consumeSingleShift(byte, into: &keys)
    case .linuxFunctionKey: consumeLinuxFunctionKey(byte, into: &keys)
    case .utf8(let received, let length):
      consumeContinuation(byte, after: received, length: length, into: &keys)
    case .paste(let matched): consumePasted(byte, matchedEndBytes: matched, into: &keys)
    }
  }

  private mutating func consumeGround(_ byte: UInt8, into keys: inout [Key]) {
    switch byte {
    case Self.escapeByte: state = .escape
    case 0x20..<0x7F: keys.append(.character(Character(Unicode.Scalar(byte))))
    case 0xC2...0xDF: state = .utf8([byte], length: 2)
    case 0xE0...0xEF: state = .utf8([byte], length: 3)
    case 0xF0...0xF4: state = .utf8([byte], length: 4)
    default:
      if let key = Self.controlKey(byte) { keys.append(key) }
    }
  }

  private mutating func consumeEscaped(_ byte: UInt8, into keys: inout [Key]) {
    state = .ground
    switch byte {
    case UInt8(ascii: "["): state = .controlSequence(parameters: [])
    case UInt8(ascii: "O"): state = .singleShift
    case UInt8(ascii: "\r"): keys.append(.newline)
    case UInt8(ascii: "b"): keys.append(.wordLeft)
    case UInt8(ascii: "f"): keys.append(.wordRight)
    default:
      keys.append(.escape)
      consumeGround(byte, into: &keys)
    }
  }

  private mutating func consumeSingleShift(_ byte: UInt8, into keys: inout [Key]) {
    state = .ground
    guard 0x40..<0x7F ~= byte else {
      consumeGround(byte, into: &keys)
      return
    }
    if let key = Self.cursorKey(final: byte) { keys.append(key) }
  }

  /// The Linux console sends F1 to F5 as `ESC [ [ A` to `ESC [ [ E`. None is a key here, but the letter must not be
  /// typed.
  private mutating func consumeLinuxFunctionKey(_ byte: UInt8, into keys: inout [Key]) {
    state = .ground
    if !(0x40..<0x7F ~= byte) { consumeGround(byte, into: &keys) }
  }

  private mutating func consumeControlSequence(
    _ byte: UInt8, after parameters: [UInt8], into keys: inout [Key]
  ) {
    switch byte {
    case UInt8(ascii: "[") where parameters.isEmpty: state = .linuxFunctionKey
    case 0x20..<0x40:
      let extended = parameters.count < Self.maximumParameterBytes ? parameters + [byte] : parameters
      state = .controlSequence(parameters: extended)
    case 0x40..<0x7F:
      state = .ground
      finishControlSequence(parameters: String(decoding: parameters, as: UTF8.self), final: byte, into: &keys)
    default:
      state = .ground
      consumeGround(byte, into: &keys)
    }
  }

  private mutating func finishControlSequence(parameters: String, final: UInt8, into keys: inout [Key]) {
    switch (parameters, Character(Unicode.Scalar(final))) {
    case ("200", "~"):
      pasteFollowsCarriageReturn = false
      state = .paste(matchedEndBytes: 0)
    case ("1", "~"), ("7", "~"): keys.append(.home)
    case ("4", "~"), ("8", "~"): keys.append(.end)
    case ("3", "~"): keys.append(.delete)
    case ("1;3", "D"), ("1;5", "D"): keys.append(.wordLeft)
    case ("1;3", "C"), ("1;5", "C"): keys.append(.wordRight)
    case ("", _):
      if let key = Self.cursorKey(final: final) { keys.append(key) }
    default: break
    }
  }

  private mutating func consumeContinuation(
    _ byte: UInt8, after received: [UInt8], length: Int, into keys: inout [Key]
  ) {
    state = .ground
    guard 0x80...0xBF ~= byte else {
      consumeGround(byte, into: &keys)
      return
    }
    let sequence = received + [byte]
    if sequence.count < length {
      state = .utf8(sequence, length: length)
    } else if let character = String(validating: sequence, as: UTF8.self)?.first {
      keys.append(.character(character))
    }
  }

  /// ESC occurs only at the start of the end marker, so a mismatch can restart the match at the current byte.
  private mutating func consumePasted(_ byte: UInt8, matchedEndBytes matched: Int, into keys: inout [Key]) {
    if byte == Self.pasteEnd[matched] {
      if matched + 1 < Self.pasteEnd.count {
        state = .paste(matchedEndBytes: matched + 1)
      } else {
        keys.append(finishPaste())
      }
      return
    }
    keep(Self.pasteEnd[..<matched])
    if byte == Self.escapeByte {
      state = .paste(matchedEndBytes: 1)
    } else {
      keep([byte])
      state = .paste(matchedEndBytes: 0)
    }
  }

  /// Line breaks are normalized here, before the limit applies: a carriage return becomes a line feed, and a line
  /// feed that follows one is dropped.
  private mutating func keep(_ bytes: some Collection<UInt8>) {
    for byte in bytes {
      let completesLineBreak = pasteFollowsCarriageReturn && byte == UInt8(ascii: "\n")
      pasteFollowsCarriageReturn = byte == UInt8(ascii: "\r")
      if !completesLineBreak && pasted.count < Self.maximumPasteBytes + Self.pasteOverrunBytes {
        pasted.append(pasteFollowsCarriageReturn ? UInt8(ascii: "\n") : byte)
      }
    }
  }

  /// Ends the paste with the whole characters that fit in `maximumPasteBytes`.
  private mutating func finishPaste() -> Key {
    let text = String(decoding: pasted, as: UTF8.self)
    pasted = []
    state = .ground
    var end = text.startIndex
    var count = 0
    for character in text {
      count += character.utf8.count
      if count > Self.maximumPasteBytes { break }
      end = text.index(after: end)
    }
    return .paste(String(text[..<end]), truncated: end < text.endIndex)
  }

  private static func controlKey(_ byte: UInt8) -> Key? {
    switch byte {
    case 0x01: .controlA
    case 0x03: .controlC
    case 0x04: .controlD
    case 0x05: .controlE
    case 0x08, 0x7F: .backspace
    case 0x09: .tab
    case 0x0A, 0x0D: .enter
    case 0x0B: .controlK
    case 0x0F: .controlO
    case 0x15: .controlU
    case 0x17: .controlW
    default: nil
    }
  }

  private static func cursorKey(final: UInt8) -> Key? {
    switch Character(Unicode.Scalar(final)) {
    case "A": .up
    case "B": .down
    case "C": .right
    case "D": .left
    case "H": .home
    case "F": .end
    default: nil
    }
  }
}

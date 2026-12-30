import Foundation
import Testing

@testable import CerebryteProtocol

// A string is checked where it stands (StrictJSON's scanner): it takes and refuses exactly the strings that decoding
// it whole and checking the result's UTF-8 took and refused, as a value, as a signed body's member name and as a
// provider body's, and resolves each to the same bytes.

/// The strings drawn from: pieces that make and break each rule, joined at random.
private let pieces: [[UInt8]] =
  [
    "a", "Z", "~", " ", "\\\"", "\\\\", "\\/", "\\b", "\\f", "\\n", "\\r", "\\t", "\\u0041",
    "\\u00e9", "\\u0000", "\\u001F", "\\u007f", "\\uD83D", "\\uDE00", "\\uDBFF", "\\uDFFF",
    "\\uDC00", "\\uFFFF", "\\u12", "\\u00G0", "\\x", "\\", "\"", "\u{E9}", "\u{1F600}", "\u{10FFFF}",
  ].map { Array($0.utf8) }
  + [
    [0x00], [0x1F], [0x7F], [0x80], [0xBF], [0xC0, 0x80], [0xC1, 0xBF], [0xC2], [0xC3, 0xA9], [0xE2, 0x82],
    [0xE0, 0x80, 0x80], [0xE0, 0xA0, 0x80], [0xED, 0xA0, 0x80], [0xED, 0x9F, 0xBF], [0xEF, 0xBB, 0xBF],
    [0xF0, 0x8F, 0xBF, 0xBF], [0xF4, 0x8F, 0xBF, 0xBF], [0xF4, 0x90, 0x80, 0x80], [0xF5, 0x80, 0x80, 0x80],
    [0xF0, 0x9F, 0x98], [0xFF],
  ]

/// What decoding the string at the start of `text` whole gives, as the scan did before it checked strings where
/// they stand: its value, escapes resolved, and where it ends; nil when it is no string.
private func decodedWhole(_ text: [UInt8]) -> (value: [UInt8], end: Int)? {
  var index = 1
  var value: [UInt8] = []
  func hexUnit() -> UInt32? {
    var unit: UInt32 = 0
    for _ in 0..<4 {
      guard index < text.count, let digit = Character(Unicode.Scalar(text[index])).hexDigitValue else {
        return nil
      }
      unit = unit << 4 | UInt32(digit)
      index += 1
    }
    return unit
  }
  let simple: [UInt8: UInt8] = [
    UInt8(ascii: "\""): 0x22, UInt8(ascii: "\\"): 0x5C, UInt8(ascii: "/"): 0x2F, UInt8(ascii: "b"): 0x08,
    UInt8(ascii: "f"): 0x0C, UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09,
  ]
  while true {
    guard index < text.count, text[index] >= 0x20 else { return nil }
    let byte = text[index]
    index += 1
    switch byte {
    case UInt8(ascii: "\""):
      return String(validating: value, as: UTF8.self) == nil ? nil : (value, index)
    case UInt8(ascii: "\\"):
      guard index < text.count else { return nil }
      let escaped = text[index]
      index += 1
      if let replacement = simple[escaped] {
        value.append(replacement)
        continue
      }
      guard escaped == UInt8(ascii: "u"), var scalar = hexUnit() else { return nil }
      if (0xD800...0xDBFF).contains(scalar) {
        guard index + 1 < text.count, text[index] == UInt8(ascii: "\\"), text[index + 1] == UInt8(ascii: "u")
        else { return nil }
        index += 2
        guard let low = hexUnit(), (0xDC00...0xDFFF).contains(low) else { return nil }
        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
      }
      guard let unicodeScalar = Unicode.Scalar(scalar) else { return nil }
      value.append(contentsOf: String(unicodeScalar).utf8)
    default:
      value.append(byte)
    }
  }
}

/// A generator of its own, so every run draws the same strings.
private struct SplitMix: RandomNumberGenerator {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
}

@Test(.timeLimit(.minutes(1))) func aStringIsTakenAsDecodingItWholeTookIt() throws {
  var random = SplitMix(state: 0x5EED)
  var taken = 0
  for _ in 0..<60_000 {
    let content = (0..<Int.random(in: 0...6, using: &random)).flatMap { _ in
      pieces.randomElement(using: &random) ?? []
    }
    let quoted = [UInt8(ascii: "\"")] + content + [UInt8(ascii: "\"")]
    let whole = decodedWhole(quoted).flatMap { $0.end == quoted.count ? $0.value : nil }
    if whole != nil { taken += 1 }
    let shown = "\(content)"

    // As a value.
    let view = try? StrictJSON.view(Data(quoted))
    #expect((view != nil) == (whole != nil), "\(shown)")
    if let view, let whole {
      #expect(view.string(atMost: whole.count) == whole, "\(shown)")
      #expect(view.isString(whole), "\(shown)")
      #expect(!view.isString(whole + [0x61]), "\(shown)")
    }
    let array = Data([UInt8(ascii: "[")] + quoted + [UInt8(ascii: "]")])
    #expect(problem { try StrictJSON.validate(array) } == (whole == nil ? .malformed : nil), "\(shown)")

    // As a signed body's member name: ASCII only. A name is held to the rules once it ends, so one that ends at a
    // quote inside the content is, before what follows it is found not to be JSON.
    let named = Data(Array("{".utf8) + quoted + Array(":1}".utf8))
    let name = decodedWhole(quoted)?.value
    let signed: StrictJSON.Problem? =
      if let name, !name.allSatisfy({ $0 < 0x80 }) { .nonASCIIMemberName } else if whole == nil {
        .malformed
      } else {
        nil
      }
    #expect(problem { try StrictJSON.validate(named) } == signed, "\(shown)")
    if let whole, signed == nil {
      #expect(try StrictJSON.validate(named)?.first?.name == whole, "\(shown)")
    }

    // As a provider body's member name: printable ASCII too.
    let provider: StrictJSON.Problem? =
      if signed == .nonASCIIMemberName {
        signed
      } else if name?.contains(where: { $0 < 0x20 || $0 == 0x7F }) == true {
        .controlInMemberName
      } else { signed }
    #expect(problem { _ = try StrictJSON.view(named) } == provider, "\(shown)")
  }
  // Both ways, many times.
  #expect(taken > 10_000)
  #expect(taken < 50_000)
}

/// What `body` threw; nil when it threw nothing.
private func problem(_ body: () throws -> Void) -> StrictJSON.Problem? {
  do {
    try body()
    return nil
  } catch {
    return error as? StrictJSON.Problem
  }
}

/// A name the same as one before it in its object, once escapes are resolved, is a duplicate: under a signed body's
/// rules byte for byte, and under a provider body's ignoring case, compared where both stand.
@Test(.timeLimit(.minutes(1))) func duplicateNamesAreComparedWhereTheyStand() {
  let signed: [(String, StrictJSON.Problem?)] = [
    (#"{"ab":1,"ab":2}"#, .duplicateMemberName), (#"{"ab":1,"a\u0062":2}"#, .duplicateMemberName),
    (#"{"ab":1,"abc":2}"#, nil), (#"{"abc":1,"ab":2}"#, nil), (#"{"ab":1,"AB":2}"#, nil),
    (#"{"":1,"":2}"#, .duplicateMemberName), (#"{"a":{"b":1},"b":2}"#, nil),
    (#"{"a":1,"b":2,"c":3,"b":4}"#, .duplicateMemberName),
  ]
  for (text, expected) in signed {
    #expect(problem { try StrictJSON.validate(Data(text.utf8)) } == expected, "\(text)")
  }
  let provider: [(String, StrictJSON.Problem?)] = [
    (#"{"ab":1,"AB":2}"#, .duplicateMemberName), (#"{"ab":1,"\u0041b":2}"#, .duplicateMemberName),
    (#"{"ab":1,"abc":2}"#, nil), (#"{"a[":1,"a{":2}"#, nil), (#"{"a@":1,"a`":2}"#, nil),
  ]
  for (text, expected) in provider {
    #expect(problem { _ = try StrictJSON.view(Data(text.utf8)) } == expected, "\(text)")
  }
}

/// A member name longer than a reader decodes is given as no name, and never matches one.
@Test(.timeLimit(.minutes(1))) func aLongNameIsNotDecoded() throws {
  let longest = String(repeating: "a", count: StrictJSONView.longestName)
  let value = try StrictJSON.view(Data(#"{"\#(longest)":1,"\#(longest)a":2}"#.utf8))
  #expect(value.members.map(\.name) == [Array(longest.utf8), nil])
  #expect(value.member(longest)?.number == "1")
  #expect(value.member(longest + "a") == nil)
}

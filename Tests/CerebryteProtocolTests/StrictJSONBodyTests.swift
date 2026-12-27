import Foundation
import Testing

@testable import CerebryteProtocol

// Ignoring members a model does not define (docs/spec/session.md, "The accept"): only members whose names are none of
// the model's own are skipped. A member of the model's is compared as when unknown members are refused.

/// A model with an optional member, as an advisory member may be added later.
private struct WithOptional: Codable, Equatable {
  var required: Int64
  var optional: Int64?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case required, optional
  }

  static let members = Set(CodingKeys.allCases.map(\.stringValue))
}

/// A model with a member that is an object.
private struct WithNested: Codable, Equatable {
  struct Inner: Codable, Equatable {
    var value: Int64
  }

  var inner: Inner

  enum CodingKeys: String, CodingKey, CaseIterable {
    case inner
  }

  static let members = Set(CodingKeys.allCases.map(\.stringValue))
}

/// A model with a string member, whose value can hold escapes and the bytes that end a member.
private struct WithText: Codable, Equatable {
  var text: String

  enum CodingKeys: String, CodingKey, CaseIterable {
    case text
  }

  static let members = Set(CodingKeys.allCases.map(\.stringValue))
}

private func ignoring<T: Codable>(_ type: T.Type, _ body: String, members: Set<String>)
  throws(StrictJSONBodyError)
  -> T
{
  try StrictJSONBody.decode(type, from: Data(body.utf8), unknownMembers: .ignored(knownMembers: members))
}

@Test(.timeLimit(.minutes(1))) func membersOutsideTheModelAreIgnoredOnlyWhenAsked() throws {
  let body = #"{"required":1,"optional":2,"advice":{"note":"x","uses":[1,true,null]},"extra":null}"#
  #expect(
    try ignoring(WithOptional.self, body, members: WithOptional.members)
      == WithOptional(required: 1, optional: 2))
  #expect(
    try ignoring(WithOptional.self, #"{"required":1,"advice":1}"#, members: WithOptional.members).optional
      == nil)
  // Only top-level names count: an ignored member may hold members named as the model's.
  #expect(
    try ignoring(
      WithOptional.self, #"{"required":1,"advice":{"optional":null,"required":"x"}}"#,
      members: WithOptional.members)
      == WithOptional(required: 1))
  #expect(throws: StrictJSONBodyError.unknownField) {
    try StrictJSONBody.decode(WithOptional.self, from: Data(body.utf8))
  }
}

/// A `null` in place of an omitted optional member is refused in either mode: the member is the model's own.
@Test(.timeLimit(.minutes(1))) func aNullForAnOptionalMemberIsRefusedWhenIgnoringMembers() throws {
  let body = #"{"required":1,"optional":null}"#
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(WithOptional.self, body, members: WithOptional.members)
  }
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(
      WithOptional.self, #"{"required":1,"optional":null,"advice":1}"#, members: WithOptional.members)
  }
  #expect(throws: StrictJSONBodyError.unknownField) {
    try StrictJSONBody.decode(WithOptional.self, from: Data(body.utf8))
  }
}

/// Only top-level members outside the model are ignored: one inside a member of the model is refused.
@Test(.timeLimit(.minutes(1))) func anUnknownMemberInsideAKnownMemberIsRefusedWhenIgnoringMembers() throws {
  #expect(
    try ignoring(
      WithNested.self, #"{"inner":{"value":1},"advice":{"value":2,"more":3}}"#, members: WithNested.members)
      == WithNested(inner: WithNested.Inner(value: 1)))
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(WithNested.self, #"{"inner":{"value":1,"more":3}}"#, members: WithNested.members)
  }
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(WithNested.self, #"{"inner":{"value":1,"more":3},"advice":1}"#, members: WithNested.members)
  }
}

/// Ignoring members loosens nothing else: the scan covers them, and the model's members are still required.
@Test(.timeLimit(.minutes(1))) func theScanAndTheModelStillApplyWhenIgnoringMembers() throws {
  let cases: [(String, StrictJSONBodyError)] = [
    (#"{"required":1,"advice":1,"advice":2}"#, .duplicateMemberName),
    (#"{"required":1,"advice":1.5}"#, .nonIntegerNumber),
    (#"{"required":1,"advice":{"depth":1e2}}"#, .nonIntegerNumber),
    (#"{"required":1,"advicé":1}"#, .nonASCIIMemberName),
    (#"{"optional":1,"advice":1}"#, .malformedBody),
    (#"{"required":"1"}"#, .malformedBody),
    (#"[1]"#, .malformedBody),
  ]
  for (body, reason) in cases {
    #expect(throws: reason, "\(body)") {
      try ignoring(WithOptional.self, body, members: WithOptional.members)
    }
  }
}

/// The scan refuses fractions and exponents, not magnitudes, so an integer of any size in an ignored member is taken.
@Test(.timeLimit(.minutes(1)), arguments: [20, 40, 400, 4000])
func anIntegerOfAnySizeInAnIgnoredMemberIsTaken(digits: Int) throws {
  let large = String(repeating: "9", count: digits)
  let body = #"{"required":1,"advice":\#(large),"more":[-\#(large)],"nested":{"n":\#(large)}}"#
  #expect(try ignoring(WithOptional.self, body, members: WithOptional.members) == WithOptional(required: 1))
}

/// A known member is matched by its name with escapes resolved, as the decoder reads it, so escaping its name does
/// not make it one to ignore: a `null` under an escaped optional name is still refused, and an escaped name that
/// repeats a known one is a duplicate.
@Test(.timeLimit(.minutes(1))) func anEscapedKnownNameIsStillKnownWhenIgnoringMembers() throws {
  #expect(
    try ignoring(
      WithOptional.self, #"{"requ\u0069red":1,"\u006fptional":2,"advice":3}"#, members: WithOptional.members)
      == WithOptional(required: 1, optional: 2))
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(WithOptional.self, #"{"required":1,"\u006fptional":null}"#, members: WithOptional.members)
  }
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(WithNested.self, #"{"inn\u0065r":{"value":1,"more":3}}"#, members: WithNested.members)
  }
  #expect(throws: StrictJSONBodyError.duplicateMemberName) {
    try ignoring(WithOptional.self, #"{"required":1,"requ\u0069red":2}"#, members: WithOptional.members)
  }
  #expect(throws: StrictJSONBodyError.duplicateMemberName) {
    try ignoring(WithOptional.self, #"{"required":1,"advice":1,"required":2}"#, members: WithOptional.members)
  }
}

/// The members kept for the comparison are cut from the body exactly, whatever whitespace and escapes surround or
/// fill them, so a value that holds `"`, `,` or `}` in a string, or an ignored member that does, changes nothing.
@Test(.timeLimit(.minutes(1))) func theMembersComparedAreCutExactlyFromTheBody() throws {
  let spaced = "{ \n\t\"required\" :\r\n 1 ,\"advice\" : [ 1 , { \"a\" : \"}\" } ] , \"optional\"\t:\t2 \n}"
  #expect(
    try ignoring(WithOptional.self, spaced, members: WithOptional.members)
      == WithOptional(required: 1, optional: 2))
  #expect(
    try ignoring(
      WithText.self, #"{"advice":"\"},{","text":"a\"b,}\\","more":"\u0022"}"#, members: WithText.members)
      == WithText(text: #"a"b,}\"#))
  #expect(throws: StrictJSONBodyError.unknownField) {
    try ignoring(
      WithNested.self, "{ \"inner\" : { \"value\" : 1 , \"more\" : 3 } , \"advice\" : 1 }",
      members: WithNested.members)
  }
  #expect(
    try ignoring(
      WithNested.self, "{ \"advice\" : { \"value\" : 2 } ,\n \"inner\" : { \"value\" : 1 } }",
      members: WithNested.members)
      == WithNested(inner: WithNested.Inner(value: 1)))
}

// Byte members are canonical base64 (docs/spec/signed-object.md, "Conventions"): one spelling for each byte string.

/// A model with a byte member, required, and one that is optional.
private struct WithBytes: Codable, Equatable {
  var bytes: Data
  var more: Data?

  enum CodingKeys: String, CodingKey, CaseIterable {
    case bytes, more
  }

  static let members = Set(CodingKeys.allCases.map(\.stringValue))
}

/// Spellings Foundation's `Data(base64Encoded:)` takes or refuses, of which only the canonical one is taken.
private let nonCanonicalSpellings = [
  "AR==",  // the byte 1, with an unused bit set: Foundation alone reads it as AQ==
  "AQ", "AQ=",  // unpadded, short padding
  "A Q==", "AQ==\n", " AQ==",  // whitespace and line breaks
  "AQ==AQ==",  // padding before the end
  "-_8=",  // the URL-safe alphabet: +/8= is canonical
  "AQ===", "====",
]

@Test(.timeLimit(.minutes(1))) func onlyCanonicalBase64SpellsBytes() {
  #expect(StrictJSONBody.bytes(base64: "AQ==") == Data([1]))
  #expect(StrictJSONBody.bytes(base64: "+/8=") == Data([0xFB, 0xFF]))
  #expect(StrictJSONBody.bytes(base64: "AQID") == Data([1, 2, 3]))
  #expect(StrictJSONBody.bytes(base64: "") == Data())
  for spelling in nonCanonicalSpellings {
    #expect(StrictJSONBody.bytes(base64: spelling) == nil, "\(spelling.debugDescription)")
  }
}

/// A byte member in any spelling but the canonical one is `malformed_body`, whether or not unknown members are
/// ignored, and whether the member is required or optional.
@Test(.timeLimit(.minutes(1)), arguments: nonCanonicalSpellings)
func aByteMemberNotInCanonicalBase64IsMalformed(spelling: String) throws {
  let text = try #require(String(data: JSONEncoder().encode(spelling), encoding: .utf8))
  for body in [#"{"bytes":\#(text)}"#, #"{"bytes":"AQ==","more":\#(text)}"#] {
    #expect(throws: StrictJSONBodyError.malformedBody, "\(body)") {
      try StrictJSONBody.decode(WithBytes.self, from: Data(body.utf8))
    }
    #expect(throws: StrictJSONBodyError.malformedBody, "\(body)") {
      try ignoring(WithBytes.self, body, members: WithBytes.members)
    }
  }
  #expect(
    try StrictJSONBody.decode(WithBytes.self, from: Data(#"{"bytes":"AQ==","more":"+/8="}"#.utf8))
      == WithBytes(bytes: Data([1]), more: Data([0xFB, 0xFF])))
}

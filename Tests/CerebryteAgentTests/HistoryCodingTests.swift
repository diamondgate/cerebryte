import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func roundTripKeepsProviderContentByteForByte() throws {
  let thinking = JSONValue.array([
    .object([
      "type": .string("thinking"), "thinking": .string("a/b \u{2028} é \u{212A}"),
      "signature": .string("EqQBCgIYAhIM+/w=="),
    ]),
    .object(["type": .string("tool_use"), "input": .object(["n": .integer(9_007_199_254_740_993)])]),
  ])
  let message = ModelMessage(
    role: .assistant,
    parts: [
      .text("done"),
      .toolCall(ToolCall(id: "c", name: "cancelJob", input: .object(["job_id": .string("j1")]))),
      .toolResult(id: "c", content: "null", isError: true),
    ],
    providerContent: ["anthropic": thinking])

  let decoded = try JSONDecoder().decode(ModelMessage.self, from: JSONEncoder().encode(message))

  #expect(decoded == message)
  #expect(try decoded.providerContent["anthropic"]?.encoded() == thinking.encoded())
}

/// The format outlives the code's own names, so it is written out here.
@Test(.timeLimit(.minutes(1))) func encodingIsExplicit() throws {
  let message = ModelMessage(
    role: .operator_,
    parts: [
      .text("t"), .toolCall(ToolCall(id: "i", name: "n", input: .object([:]))),
      .toolResult(id: "i", content: "c", isError: false),
    ])
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys

  let text = try #require(String(data: encoder.encode(message), encoding: .utf8))

  #expect(
    text
      == #"{"parts":[{"kind":"text","text":"t"},{"id":"i","input":{},"kind":"tool_call","name":"n"},"#
      + #"{"content":"c","id":"i","isError":false,"kind":"tool_result"}],"#
      + #""providerContent":{},"role":"operator","v":1}"#)
}

@Test(.timeLimit(.minutes(1))) func unknownVersionIsRefused() {
  #expect(throws: DecodingError.self) {
    try decode(#"{"v":2,"role":"operator","parts":[],"providerContent":{}}"#)
  }
}

@Test(.timeLimit(.minutes(1))) func unknownPartKindIsRefused() {
  #expect(throws: DecodingError.self) {
    try decode(#"{"v":1,"role":"operator","parts":[{"kind":"image"}],"providerContent":{}}"#)
  }
}

@Test(.timeLimit(.minutes(1))) func unknownRoleIsRefused() {
  #expect(throws: DecodingError.self) {
    try decode(#"{"v":1,"role":"system","parts":[],"providerContent":{}}"#)
  }
}

private func decode(_ text: String) throws -> ModelMessage {
  try JSONDecoder().decode(ModelMessage.self, from: Data(text.utf8))
}

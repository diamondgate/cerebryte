import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func jsonValueRoundTripsWithSortedKeys() throws {
  let value = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"b":1,"a":[true,null,"x"]}"#.utf8))
  #expect(value["a"] == .array([.bool(true), .null, .string("x")]))
  #expect(value["b"] == .integer(1))
  #expect(value["c"] == nil)
  #expect(String(decoding: try value.encoded(), as: UTF8.self) == #"{"a":[true,null,"x"],"b":1}"#)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: ["9223372036854775807", "-9223372036854775808", "9007199254740993", "-1"])
func largeIntegersRoundTripExactly(text: String) throws {
  #expect(try reencoded(text) == text)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: ["9223372036854775808", "1e300", "[1e300]", #"{"a":[{"b":9223372036854775808}]}"#])
func integerBeyondInt64IsRejected(text: String) {
  #expect {
    try decoded(text)
  } throws: { error in
    guard case DecodingError.dataCorrupted(let context) = error else { return false }
    return context.debugDescription.contains("integer out of range")
  }
}

@Test(.timeLimit(.minutes(1))) func nestingIsBounded() throws {
  func nested(_ depth: Int) -> String {
    String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
  }

  #expect(try reencoded(nested(64)) == nested(64))
  #expect(throws: DecodingError.self) { try decoded(nested(65)) }
  #expect(throws: DecodingError.self) { try decoded(nested(500)) }
}

@Test(.timeLimit(.minutes(1))) func doublesRoundTrip() throws {
  #expect(try decoded("1.5") == .number(1.5))
  #expect(try reencoded("1.5") == "1.5")
  #expect(try reencoded("-0.0") == "-0")
  #expect(try decoded(reencoded("-0.0")) == .number(-0.0))
  #expect(try decoded(reencoded("-0.0")) != .integer(0))
  #expect(try decoded("1e-7") == .number(1e-7))
  #expect(try decoded(reencoded("1e-7")) == .number(1e-7))
}

@Test(.timeLimit(.minutes(1))) func nestedKeysAreSorted() throws {
  #expect(
    try reencoded(#"{"b":{"z":1,"a":2},"a":[{"y":1,"x":2}]}"#)
      == #"{"a":[{"x":2,"y":1}],"b":{"a":2,"z":1}}"#)
}

@Test(.timeLimit(.minutes(1))) func scriptedProviderReplaysTurnsAndRecordsRequests() async throws {
  let first: [ModelEvent] = [.textDelta("one"), .stop(.endTurn)]
  let second: [ModelEvent] = [.textDelta("two"), .stop(.endTurn)]
  let provider = ScriptedProvider(turns: [first, second])

  #expect(provider.id == "scripted")
  #expect(try await events(of: provider.stream(request(system: "a"))) == first)
  #expect(try await events(of: provider.stream(request(system: "b"))) == second)
  #expect(provider.requests.map(\.system) == ["a", "b"])
}

@Test(.timeLimit(.minutes(1))) func scriptedProviderFailsMidStream() async {
  let provider = ScriptedProvider(
    turns: [[.textDelta("par"), .stop(.endTurn)]], failAfter: [0: (1, .streamEnded)])
  var received: [ModelEvent] = []

  await #expect(throws: ProviderError.streamEnded) {
    for try await event in provider.stream(request()) { received.append(event) }
  }
  #expect(received == [.textDelta("par")])
}

@Test(.timeLimit(.minutes(1))) func scriptedProviderThrowsWhenItsScriptRunsOut() async {
  let provider = ScriptedProvider(turns: [])

  await #expect(throws: ProviderError.streamEnded) {
    _ = try await events(of: provider.stream(request()))
  }
}

private func decoded(_ text: String) throws -> JSONValue {
  try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func reencoded(_ text: String) throws -> String {
  String(decoding: try decoded(text).encoded(), as: UTF8.self)
}

private func request(system: String = "") -> ModelRequest {
  ModelRequest(
    system: system, messages: [], tools: [],
    route: Route(name: "default", provider: "scripted", model: "model", effort: "low"))
}

private func events(of stream: AsyncThrowingStream<ModelEvent, any Error>) async throws -> [ModelEvent] {
  var events: [ModelEvent] = []
  for try await event in stream { events.append(event) }
  return events
}

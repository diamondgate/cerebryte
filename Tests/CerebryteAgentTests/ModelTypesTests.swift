import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func jsonValueRoundTripsWithSortedKeys() throws {
  let value = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"b":1,"a":[true,null,"x"]}"#.utf8))
  #expect(value["a"] == .array([.bool(true), .null, .string("x")]))
  #expect(value["b"] == .number(1))
  #expect(value["c"] == nil)
  #expect(String(decoding: try value.encoded(), as: UTF8.self) == #"{"a":[true,null,"x"],"b":1}"#)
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

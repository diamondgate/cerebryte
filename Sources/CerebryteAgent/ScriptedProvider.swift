import Synchronization

/// A provider that replays prepared events, for running a conversation without a model.
public final class ScriptedProvider: ModelProvider {
  public let id: String
  private let turns: [[ModelEvent]]
  private let failAfter: [Int: (events: Int, error: ProviderError)]
  private let recorded = Mutex<[ModelRequest]>([])

  /// Call `n` of `stream`, counting from zero, replays `turns[n]`; a call past the last turn throws
  /// `ProviderError.streamEnded`. `failAfter[n]` makes call `n` throw its error after that many of its events.
  public init(
    id: String = "scripted", turns: [[ModelEvent]],
    failAfter: [Int: (events: Int, error: ProviderError)] = [:]
  ) {
    self.id = id
    self.turns = turns
    self.failAfter = failAfter
  }

  /// Every request received, oldest first.
  public var requests: [ModelRequest] { recorded.withLock { $0 } }

  public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
    let call = recorded.withLock { requests in
      requests.append(request)
      return requests.count - 1
    }
    let turn = turns.indices.contains(call) ? turns[call] : nil
    let failure = failAfter[call]
    return AsyncThrowingStream { continuation in
      let events = turn ?? []
      for event in events.prefix(failure?.events ?? events.count) { continuation.yield(event) }
      continuation.finish(throwing: failure?.error ?? (turn == nil ? ProviderError.streamEnded : nil))
    }
  }
}

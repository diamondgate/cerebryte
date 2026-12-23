/// Answers with the Anthropic Messages API, over whichever transport it is given.
///
/// A request is sent under the credential chain's credential, and sent again as ``RetryPolicy`` allows. When the
/// API answers 401, the chain is asked for another credential once, and the request is sent once more under it,
/// never under the refused value again. A 401 to that one too is told to the chain, which asks no source for
/// another, and the request fails. Ending the stream, or canceling the task that reads it, cancels the request,
/// and nothing more is sent.
public struct AnthropicProvider: ModelProvider {
  public let id = AnthropicRequest.providerID
  private let credentials: CredentialChain
  private let transport: any ModelTransport
  private let retry: RetryPolicy
  private let sleeper: any Clock<Duration>

  public init(
    credentials: CredentialChain, transport: any ModelTransport, retry: RetryPolicy = .init(),
    sleeper: any Clock<Duration> = ContinuousClock()
  ) {
    self.credentials = credentials
    self.transport = transport
    self.retry = retry
    self.sleeper = sleeper
  }

  public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error> {
    AsyncThrowingStream { continuation in
      let task = Task {
        do {
          try await respond(to: request) { continuation.yield($0) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  private func respond(to request: ModelRequest, yield: (ModelEvent) -> Void) async throws {
    let credential = try await credentials.credential(for: id)
    let response: HTTPStreamResponse
    do {
      response = try await send(request, with: credential)
    } catch is CredentialRefused {
      try await respond(to: request, replacing: credential, yield: yield)
      return
    }
    try await response.readEvents(yield)
  }

  /// Sends `request` once more under another credential than `refused`. A 401 to that one is told to the chain,
  /// so that it is not sent again either; no other failure is. Until an event is passed on, whatever fails reads
  /// as `.unauthorized`, so the router tries no other route, which would refresh again: one request refreshes
  /// once.
  private func respond(
    to request: ModelRequest, replacing refused: Credential, yield: (ModelEvent) -> Void
  ) async throws {
    var answered = false
    do {
      // Compared by value, since another source can hold the same key.
      guard let fresh = try await credentials.refresh(after: refused, for: id),
        fresh.kind.value != refused.kind.value
      else { throw ProviderError.unauthorized }
      let response: HTTPStreamResponse
      do {
        response = try await send(request, with: fresh)
      } catch is CredentialRefused {
        await credentials.reject(fresh, for: id)
        throw ProviderError.unauthorized
      }
      try await response.readEvents { event in
        answered = true
        yield(event)
      }
    } catch {
      guard answered || error is CancellationError else { throw ProviderError.unauthorized }
      throw error
    }
  }

  private func send(_ request: ModelRequest, with credential: Credential) async throws -> HTTPStreamResponse {
    try await retry.response(
      to: AnthropicRequest.make(request, credential: credential), over: transport, sleeper: sleeper)
  }
}

/// Answers with the Anthropic Messages API, over whichever transport it is given.
///
/// A request is sent under the credential chain's credential, and sent again as ``RetryPolicy`` allows. When the
/// API refuses the credential, the chain is asked for another once, and the request is sent once more under it,
/// never under the refused value again. Ending the stream, or cancelling the task that reads it, cancels the
/// request, and nothing more is sent.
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
    } catch ProviderError.unauthorized {
      // Compared by value, since another source can hold the same key.
      guard let fresh = try await credentials.refresh(after: credential, for: id),
        fresh.kind.value != credential.kind.value
      else { throw ProviderError.unauthorized }
      response = try await send(request, with: fresh)
    }
    try await response.readEvents(yield)
  }

  private func send(_ request: ModelRequest, with credential: Credential) async throws -> HTTPStreamResponse {
    try await retry.response(
      to: AnthropicRequest.make(request, credential: credential), over: transport, sleeper: sleeper)
  }
}

import CerebryteAgent
import Crypto
import Foundation
import Synchronization
import Testing

@Test(.timeLimit(.minutes(1))) func rejectedValueIsSkipped() async throws {
  let refused = fakeValue()
  let fallback = fakeValue()
  // As a Keychain still holding a key the provider refused.
  let stale = RepeatingSource(name: "keychain", value: refused)
  let later = RepeatingSource(name: "environment", value: fallback)
  let chain = RejectedCredentials([stale, later]).chain

  let first = try await chain.credential(for: "anthropic")
  #expect(first.source == "keychain")
  let fresh = try #require(try await chain.refresh(after: first, for: "anthropic"))
  #expect(fresh.source == "environment")

  let next = try await chain.credential(for: "anthropic")
  #expect(next.source == "environment")
  // The first answer, and the two asks it was passed over.
  #expect(stale.asks == 3)
  #expect(stale.invalidations == 1)
}

/// Still given after the refusal, the value is passed over from then on.
@Test(.timeLimit(.minutes(1))) func refusedValueStillGivenIsRemembered() async throws {
  let source = RepeatingSource(name: "keychain", value: fakeValue())
  let chain = RejectedCredentials([source]).chain

  let first = try await chain.credential(for: "anthropic")
  #expect(try await chain.refresh(after: first, for: "anthropic") == nil)

  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
}

/// A source that gives another value after the refusal, and then the refused one again, has the refused one
/// passed over.
@Test(.timeLimit(.minutes(1))) func refusedValueGivenAgainAfterAnotherIsPassedOver() async throws {
  let refused = fakeValue()
  let other = fakeValue()
  let source = RepeatingSource(name: "keychain", values: [refused, other, refused])
  let chain = RejectedCredentials([source]).chain

  let first = try await chain.credential(for: "anthropic")
  #expect(key(of: first) == refused)
  let fresh = try #require(try await chain.refresh(after: first, for: "anthropic"))
  #expect(key(of: fresh) == other)

  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
  #expect(source.asks == 3)
}

/// Another request read a newer value before the older one was refused: the older one is what is passed over.
@Test(.timeLimit(.minutes(1))) func refusalRemembersTheRefusedValueNotTheLastGiven() async throws {
  let older = fakeValue()
  let newer = fakeValue()
  let source = RepeatingSource(name: "keychain", values: [older, newer, newer, older])
  let chain = RejectedCredentials([source]).chain

  let first = try await chain.credential(for: "anthropic")
  #expect(key(of: try await chain.credential(for: "anthropic")) == newer)
  let fresh = try #require(try await chain.refresh(after: first, for: "anthropic"))
  #expect(key(of: fresh) == newer)

  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
}

/// A rejection reported without a refresh asks no source for another, and the value is passed over from then on.
@Test(.timeLimit(.minutes(1))) func rejectedWithoutARefreshIsPassedOver() async throws {
  let stale = RepeatingSource(name: "ant", value: fakeValue())
  let later = RepeatingSource(name: "environment", value: fakeValue())
  let chain = RejectedCredentials([stale, later]).chain

  let first = try await chain.credential(for: "anthropic")
  await chain.reject(first, for: "anthropic")
  #expect(stale.asks == 1 && later.asks == 0)
  #expect(stale.invalidations == 1 && later.invalidations == 0)

  #expect(try await chain.credential(for: "anthropic").source == "environment")
}

@Test(.timeLimit(.minutes(1))) func rejectedValueIsSkippedFromAnotherSource() async throws {
  let shared = fakeValue()
  let signIn = RepeatingSource(name: "ant", value: shared)
  let same = RepeatingSource(name: "environment", value: shared)
  let chain = RejectedCredentials([signIn, same]).chain

  let first = try await chain.credential(for: "anthropic")
  #expect(try await chain.refresh(after: first, for: "anthropic") == nil)
  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
}

@Test(.timeLimit(.minutes(1))) func unrefusedValuesPassThrough() async throws {
  let source = RepeatingSource(name: "keychain", value: fakeValue())
  let chain = RejectedCredentials([source]).chain

  for _ in 0..<3 { #expect(try await chain.credential(for: "anthropic").source == "keychain") }
  #expect(source.asks == 3)
}

/// A refused value's hash is kept in memory only: neither the chain's log, nor a dump of the chain, shows it.
@Test(.timeLimit(.minutes(1))) func rejectedHashIsNeverShown() async throws {
  let refused = fakeValue()
  let log = LogRecord()
  let chain = RejectedCredentials(
    [RepeatingSource(name: "keychain", value: refused), BrokenSource()], logger: log.logger
  )
  .chain

  let first = try await chain.credential(for: "anthropic")
  await #expect(throws: ProviderError.noCredential) {
    try await chain.refresh(after: first, for: "anthropic")
  }
  var dumped = ""
  dump(chain, to: &dumped)

  let digest = Data(SHA256.hash(data: Data(refused.utf8)))
  let forms = [
    digest.map { String(format: "%02x", $0) }.joined(), digest.map { String(format: "%02X", $0) }.joined(),
    digest.base64EncodedString(), refused,
  ]
  #expect(log.all.count == 1)
  for text in log.all + [dumped] {
    for form in forms { #expect(!text.contains(form)) }
  }
}

private func fakeValue() -> String { "fake-\(UUID().uuidString)" }

private func key(of credential: Credential) -> String {
  switch credential.kind {
  case .apiKey(let value), .bearer(let value): value
  }
}

/// Gives its values as API keys, one per ask, then the last every time, as a store that still holds it does.
final class RepeatingSource: CredentialSource {
  let name: String
  private let values: [String]
  private let counts = Mutex((asks: 0, invalidations: 0))

  convenience init(name: String, value: String) { self.init(name: name, values: [value]) }

  init(name: String, values: [String]) {
    self.name = name
    self.values = values
  }

  var asks: Int { counts.withLock { $0.asks } }
  var invalidations: Int { counts.withLock { $0.invalidations } }

  func credential(for provider: String) async throws -> Credential? {
    let asks = counts.withLock { counts in
      counts.asks += 1
      return counts.asks
    }
    return try Credential(kind: .apiKey(values[min(asks, values.count) - 1]), source: name)
  }

  func invalidate(for provider: String) async { counts.withLock { $0.invalidations += 1 } }
}

private struct BrokenSource: CredentialSource {
  let name = "broken"

  func credential(for provider: String) async throws -> Credential? {
    throw CocoaError(.fileReadNoPermission)
  }

  func invalidate(for provider: String) async {}
}

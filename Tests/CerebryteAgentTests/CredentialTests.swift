import CerebryteAgent
import Foundation
import Logging
import Synchronization
import Testing

@Test(.timeLimit(.minutes(1))) func firstAnsweringSourceWins() async throws {
  let silent = FakeSource(name: "silent", answers: [.none])
  let first = FakeSource(name: "first", answers: [.value(fakeValue())])
  let second = FakeSource(name: "second", answers: [.value(fakeValue())])

  let credential = try await CredentialChain([silent, first, second]).credential(for: "anthropic")

  #expect(credential.source == "first")
  #expect(value(of: credential) == first.valuesGiven.first)
  #expect(silent.asks == 1)
  #expect(second.asks == 0)
}

@Test(.timeLimit(.minutes(1))) func noSourceThrowsNoCredential() async {
  let chain = CredentialChain([FakeSource(name: "silent", answers: [.none])])

  await #expect(throws: ProviderError.noCredential) { try await chain.credential(for: "anthropic") }
  await #expect(throws: ProviderError.noCredential) {
    try await CredentialChain([]).credential(for: "anthropic")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func descriptionNeverContainsValue(bearer: Bool) throws {
  let secret = fakeValue()
  let credential = try Credential(kind: bearer ? .bearer(secret) : .apiKey(secret), source: "test")
  var dumped = ""
  dump(credential, to: &dumped)
  var dumpedKind = ""
  dump(credential.kind, to: &dumpedKind)
  let metadata: Logger.Metadata = [
    "credential": "\(credential)", "kind": .stringConvertible(credential.kind),
  ]
  let log = LogRecord()
  log.logger.info("using \(credential)", metadata: metadata)

  #expect(credential.description == "credential from test")
  #expect(credential.debugDescription == "credential from test")
  let shown = [
    "\(credential)", String(reflecting: credential), dumped, "\(credential.kind)",
    String(reflecting: credential.kind),
    dumpedKind, "\(metadata)",
  ]
  for text in shown + log.all { #expect(!text.contains(secret)) }
  #expect(log.all.count == 1)
}

@Test(.timeLimit(.minutes(1))) func environmentSourceReadsAnthropicKey() async throws {
  let key = fakeValue()
  let source = EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": key, "OTHER_KEY": fakeValue()])

  let answer = try await source.credential(for: "anthropic")
  let credential = try #require(answer)

  #expect(source.name == "environment")
  #expect(credential.source == "environment")
  guard case .apiKey(let read) = credential.kind else {
    Issue.record("the environment key is not an API key")
    return
  }
  #expect(read == key)
  var dumped = ""
  dump(source, to: &dumped)
  #expect(!dumped.contains(key) && !"\(source)".contains(key) && !String(reflecting: source).contains(key))
}

@Test(.timeLimit(.minutes(1))) func invalidEnvironmentKeyThrows() async {
  let source = EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": "fake\r\nkey"])

  await #expect(throws: CredentialError.invalidValue(source: "environment")) {
    try await source.credential(for: "anthropic")
  }
}

@Test(.timeLimit(.minutes(1))) func environmentSourceIgnoresOtherProviders() async throws {
  let source = EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": fakeValue()])

  for provider in ["scripted", "Anthropic", ""] {
    #expect(try await source.credential(for: provider) == nil)
  }
}

@Test(.timeLimit(.minutes(1))) func emptyOrMissingEnvironmentKeyDoesNotAnswer() async throws {
  for variables in [["ANTHROPIC_API_KEY": ""], [:], ["OTHER_KEY": fakeValue()]] {
    #expect(try await EnvironmentCredentialSource(variables: variables).credential(for: "anthropic") == nil)
  }
}

@Test(.timeLimit(.minutes(1))) func refreshInvalidatesThenAsksOnce() async throws {
  let silent = FakeSource(name: "silent", answers: [.none])
  let signIn = FakeSource(name: "sign-in", answers: [.value(fakeValue()), .value(fakeValue())])
  let later = FakeSource(name: "later", answers: [.value(fakeValue())])
  let chain = CredentialChain([silent, signIn, later])
  let rejected = try await chain.credential(for: "anthropic")

  let fresh = try #require(try await chain.refresh(after: rejected, for: "anthropic"))

  #expect(fresh.source == "sign-in")
  #expect(value(of: fresh) == signIn.valuesGiven.last)
  #expect(value(of: fresh) != value(of: rejected))
  #expect(signIn.invalidated == ["anthropic"])
  #expect(silent.invalidated.isEmpty && later.invalidated.isEmpty)
  #expect(silent.asks == 2 && signIn.asks == 2 && later.asks == 0)
}

@Test(.timeLimit(.minutes(1))) func rejectInvalidatesTheSourceAndAsksNone() async throws {
  let silent = FakeSource(name: "silent", answers: [.none])
  let signIn = FakeSource(name: "sign-in", answers: [.value(fakeValue())])
  let later = FakeSource(name: "later", answers: [.value(fakeValue())])
  let chain = CredentialChain([silent, signIn, later])
  let rejected = try await chain.credential(for: "anthropic")

  await chain.reject(rejected, for: "anthropic")

  #expect(signIn.invalidated == ["anthropic"])
  #expect(silent.invalidated.isEmpty && later.invalidated.isEmpty)
  #expect(silent.asks == 1 && signIn.asks == 1 && later.asks == 0)
}

@Test(.timeLimit(.minutes(1))) func refreshNeverResendsTheRejectedCredential() async throws {
  let stuck = FakeSource(name: "stuck", answers: [.value(fakeValue())])
  let stuckChain = CredentialChain([stuck, FakeSource(name: "later", answers: [.value(fakeValue())])])
  let rejected = try await stuckChain.credential(for: "anthropic")
  #expect(try await stuckChain.refresh(after: rejected, for: "anthropic") == nil)
  #expect(stuck.invalidated == ["anthropic"] && stuck.asks == 2)

  let environment = CredentialChain([
    EnvironmentCredentialSource(variables: ["ANTHROPIC_API_KEY": fakeValue()])
  ])
  let rejectedKey = try await environment.credential(for: "anthropic")
  #expect(try await environment.refresh(after: rejectedKey, for: "anthropic") == nil)
}

@Test(.timeLimit(.minutes(1))) func refreshMovesOnWhenTheRejectedSourceStopsAnswering() async throws {
  let signIn = FakeSource(name: "sign-in", answers: [.value(fakeValue()), .none])
  let later = FakeSource(name: "later", answers: [.value(fakeValue()), .none])
  let chain = CredentialChain([signIn, later])
  let rejected = try await chain.credential(for: "anthropic")

  let next = try #require(try await chain.refresh(after: rejected, for: "anthropic"))
  #expect(next.source == "later")

  #expect(try await chain.refresh(after: next, for: "anthropic") == nil)
  #expect(later.invalidated == ["anthropic"])
}

@Test(.timeLimit(.minutes(1)), arguments: SourceFailure.allCases)
func throwingSourceStopsTheChain(failure: SourceFailure) async {
  let log = LogRecord()
  let broken = FakeSource(name: "broken", answers: [failure.answer])
  let later = FakeSource(name: "later", answers: [.value(fakeValue())])
  let chain = CredentialChain([broken, later], logger: log.logger)

  await #expect(throws: failure.expected) { try await chain.credential(for: "anthropic") }

  #expect(later.asks == 0)
  // An interrupt while a source answers is the operator's doing, not a failure of the source.
  let logged =
    failure == .cancellation ? [] : ["warning tui_credential_source_failed provider=anthropic source=broken"]
  #expect(log.all == logged)
}

@Test(.timeLimit(.minutes(1))) func chainNamesTheSourceOfTheLastCredentialItGave() async throws {
  let silent = FakeSource(name: "silent", answers: [.none])
  let signIn = FakeSource(name: "sign-in", answers: [.value(fakeValue()), .none])
  let later = FakeSource(name: "later", answers: [.value(fakeValue())])
  let chain = CredentialChain([silent, signIn, later])
  #expect(chain.lastSource == nil)

  let first = try await chain.credential(for: "anthropic")
  #expect(chain.lastSource == "sign-in")
  let second = try #require(try await chain.refresh(after: first, for: "anthropic"))
  #expect(chain.lastSource == "later")
  // A refresh that finds none to give names none.
  #expect(try await chain.refresh(after: second, for: "anthropic") == nil)
  #expect(chain.lastSource == nil)

  // A chain that never gave a credential names no source.
  let none = CredentialChain([silent])
  await #expect(throws: ProviderError.noCredential) { try await none.credential(for: "anthropic") }
  #expect(none.lastSource == nil)
}

@Test(.timeLimit(.minutes(1))) func refreshFailsClosedWhenASourceThrows() async throws {
  let broken = FakeSource(name: "broken", answers: [.none, .failure(ProviderError.unreachable)])
  let signIn = FakeSource(name: "sign-in", answers: [.value(fakeValue())])
  let later = FakeSource(name: "later", answers: [.value(fakeValue())])
  let chain = CredentialChain([broken, signIn, later], logger: LogRecord().logger)
  let rejected = try await chain.credential(for: "anthropic")

  await #expect(throws: ProviderError.unreachable) {
    try await chain.refresh(after: rejected, for: "anthropic")
  }
  #expect(later.asks == 0)
}

@Test(.timeLimit(.minutes(1)), arguments: InvalidValue.allCases)
func invalidValuesAreRefused(invalid: InvalidValue) {
  for kind in [Credential.Kind.apiKey(invalid.value), .bearer(invalid.value)] {
    #expect(throws: CredentialError.invalidValue(source: "test")) {
      try Credential(kind: kind, source: "test")
    }
  }
  #expect("\(CredentialError.invalidValue(source: "test"))" == "invalid credential from test")
}

@Test(.timeLimit(.minutes(1))) func everyVisibleASCIIValueUpToTheLimitIsAccepted() throws {
  let visible = String(decoding: Array(UInt8(0x21)...UInt8(0x7E)), as: UTF8.self)
  let longest = String(repeating: "f", count: 4096)

  #expect(value(of: try Credential(kind: .apiKey(visible), source: "test")) == visible)
  #expect(value(of: try Credential(kind: .bearer(longest), source: "test")) == longest)
}

enum InvalidValue: CaseIterable, Sendable {
  case empty, carriageReturnLineFeed, lineFeed, space, tab, nonASCII, delete, overLong

  var value: String {
    switch self {
    case .empty: ""
    case .carriageReturnLineFeed: "fake\r\nkey"
    case .lineFeed: "fake\nkey"
    case .space: "fake key"
    case .tab: "fake\tkey"
    case .nonASCII: "fake-clé"
    case .delete: "fake\u{7F}"
    case .overLong: String(repeating: "f", count: 4097)
    }
  }
}

private func fakeValue() -> String { "fake-\(UUID().uuidString)" }

private func value(of credential: Credential) -> String {
  switch credential.kind {
  case .apiKey(let value), .bearer(let value): value
  }
}

enum SourceFailure: CaseIterable, Sendable {
  case otherError, providerError, cancellation, invalidValue

  fileprivate var answer: FakeSource.Answer {
    switch self {
    case .otherError: .failure(CocoaError(.fileReadNoPermission))
    case .providerError: .failure(ProviderError.unreachable)
    case .cancellation: .failure(CancellationError())
    case .invalidValue: .value("fake key")
    }
  }

  var expected: ProviderError { self == .providerError ? .unreachable : .noCredential }
}

/// Answers from a script, one per ask, repeating the last; values become API keys.
private final class FakeSource: CredentialSource {
  enum Answer: Sendable {
    case none
    case value(String)
    case failure(any Error & Sendable)
  }

  let name: String
  private let answers: [Answer]
  private let state = Mutex((asks: 0, invalidated: [String](), valuesGiven: [String]()))

  init(name: String, answers: [Answer]) {
    self.name = name
    self.answers = answers
  }

  var asks: Int { state.withLock { $0.asks } }
  var invalidated: [String] { state.withLock { $0.invalidated } }
  var valuesGiven: [String] { state.withLock { $0.valuesGiven } }

  func credential(for provider: String) async throws -> Credential? {
    let answer = state.withLock { state in
      state.asks += 1
      return answers[min(state.asks, answers.count) - 1]
    }
    switch answer {
    case .none: return nil
    case .failure(let error): throw error
    case .value(let value):
      let credential = try Credential(kind: .apiKey(value), source: name)
      state.withLock { $0.valuesGiven.append(value) }
      return credential
    }
  }

  func invalidate(for provider: String) async {
    state.withLock { $0.invalidated.append(provider) }
  }
}

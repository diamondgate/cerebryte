import Crypto
import Foundation
import Logging
import Synchronization

/// Credential sources that pass over any value a provider has refused while this process runs, from whichever
/// source gives it again: a Keychain item or an environment variable still holds a refused key until the operator
/// replaces it, and without this every request would be sent under it first.
///
/// A source learns that its last value was refused when the chain invalidates it. The value is remembered only if
/// the source, asked again, still gives it: one that gives another has had its key changed meanwhile, and the
/// refusal may have been of the old one. Each value is remembered as its SHA-256, and only in memory: a hash is
/// never logged, shown or written, since even a key's hash would tie records together.
public struct RejectedCredentials: Sendable {
  /// The sources, in order, each passing over refused values.
  public let chain: CredentialChain

  public init(_ sources: [any CredentialSource], logger: Logger = Logger(label: "cerebryte.agent")) {
    let refused = RefusedValues()
    chain = CredentialChain(sources.map { PassingOverRefused($0, refused: refused) }, logger: logger)
  }
}

/// The hashes of every value refused so far.
private final class RefusedValues: Sendable, CustomReflectable {
  private let digests = Mutex<Set<SHA256.Digest>>([])

  func insert(_ digest: SHA256.Digest) { _ = digests.withLock { $0.insert(digest) } }

  func contains(_ digest: SHA256.Digest) -> Bool { digests.withLock { $0.contains(digest) } }

  var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// `source`, answering nil in place of a refused value, so the chain moves on to the next source.
private final class PassingOverRefused: CredentialSource, CustomReflectable {
  let name: String
  private let source: any CredentialSource
  private let refused: RefusedValues
  /// The hash of the value last given for each provider: the one refused when the chain invalidates this source.
  private let lastGiven = Mutex<[String: SHA256.Digest]>([:])

  init(_ source: any CredentialSource, refused: RefusedValues) {
    name = source.name
    self.source = source
    self.refused = refused
  }

  func credential(for provider: String) async throws -> Credential? {
    guard let credential = try await source.credential(for: provider) else { return nil }
    let digest = Self.digest(of: credential)
    guard !refused.contains(digest) else { return nil }
    lastGiven.withLock { $0[provider] = digest }
    return credential
  }

  func invalidate(for provider: String) async {
    let given = lastGiven.withLock { $0.removeValue(forKey: provider) }
    await source.invalidate(for: provider)
    // A source that now fails or gives nothing is asked again by the chain, which reports it.
    guard let given, let current = try? await source.credential(for: provider),
      Self.digest(of: current) == given
    else { return }
    refused.insert(given)
  }

  private static func digest(of credential: Credential) -> SHA256.Digest {
    SHA256.hash(data: Data(credential.kind.value.utf8))
  }

  var customMirror: Mirror { Mirror(self, children: ["name": name]) }
}

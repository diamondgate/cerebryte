import Crypto
import Foundation
import Logging
import Synchronization

/// Credential sources that pass over any value a provider has refused while this process runs, from whichever
/// source gives it again: a Keychain item or an environment variable still holds a refused key until the operator
/// replaces it, and without this every request would be sent under it first.
///
/// A value is remembered when the chain is told it was refused, every refusal of a request included, whatever its
/// source gives afterward: a source that gives another value and then the refused one again still has it passed
/// over. The record of refusals keeps only a SHA-256 of each value, and only in memory: a hash is never logged,
/// shown or written, since even a key's hash would tie records together.
public struct RejectedCredentials: Sendable {
  /// The sources, in order, passing over refused values.
  public let chain: CredentialChain

  public init(_ sources: [any CredentialSource], logger: Logger = Logger(label: "cerebryte.agent")) {
    chain = CredentialChain(sources, logger: logger, refused: RefusedValues())
  }
}

/// The hashes of every value refused so far.
final class RefusedValues: Sendable, CustomReflectable {
  private let digests = Mutex<Set<SHA256.Digest>>([])

  func insert(_ credential: Credential) { _ = digests.withLock { $0.insert(Self.digest(of: credential)) } }

  func contains(_ credential: Credential) -> Bool {
    digests.withLock { $0.contains(Self.digest(of: credential)) }
  }

  private static func digest(of credential: Credential) -> SHA256.Digest {
    SHA256.hash(data: Data(credential.kind.value.utf8))
  }

  var customMirror: Mirror { Mirror(self, children: [:]) }
}

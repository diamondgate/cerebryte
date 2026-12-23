import Logging
import Synchronization

/// A model provider's secret and the source it came from. Nothing that shows it, `description`,
/// `debugDescription` or a mirror, contains the secret.
public struct Credential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  /// The secret, by the header it may be sent in.
  public enum Kind: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// A developer API key.
    case apiKey(String)
    /// An access token, such as a CLI sign-in's: only ever sent as `Authorization: Bearer`.
    case bearer(String)

    var value: String {
      switch self {
      case .apiKey(let value), .bearer(let value): value
      }
    }

    public var description: String {
      switch self {
      case .apiKey: "API key"
      case .bearer: "bearer token"
      }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
  }

  /// The longest value taken, in bytes.
  static let maximumLength = 4096

  public let kind: Kind
  /// The name of the source that gave it.
  public let source: String

  /// Refuses a value that is empty, longer than 4096 bytes, or has anything but visible ASCII, so a value can
  /// always be sent as a header as it is.
  public init(kind: Kind, source: String) throws(CredentialError) {
    let bytes = kind.value.utf8
    guard !bytes.isEmpty, bytes.count <= Self.maximumLength, bytes.allSatisfy({ (0x21...0x7E).contains($0) })
    else {
      throw .invalidValue(source: source)
    }
    self.kind = kind
    self.source = source
  }

  public var description: String { "credential from \(source)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Why a credential could not be made. It names the source, never the value.
public enum CredentialError: Error, Equatable, CustomStringConvertible {
  case invalidValue(source: String)

  public var description: String {
    switch self {
    case .invalidValue(let source): "invalid credential from \(source)"
    }
  }
}

/// A place a provider's credential may be kept.
public protocol CredentialSource: Sendable {
  /// Names this source in the credentials it gives.
  var name: String { get }
  /// The credential for `provider`, or `nil` when this source keeps none. A throw means the source keeps one
  /// but could not give it.
  func credential(for provider: String) async throws -> Credential?
  /// Forgets any credential kept for `provider`, after the provider refused it.
  func invalidate(for provider: String) async
}

/// Credential sources in order of preference. A mirror shows only the sources' names, since a source may keep its
/// value where a mirror would show it.
public struct CredentialChain: Sendable, CustomReflectable {
  private let sources: [any CredentialSource]
  private let logger: Logger
  private let answered = LastAnswer()
  /// The values refused so far, passed over from whichever source gives them; nil in a chain that keeps none.
  private let refused: RefusedValues?

  /// The name of the source of the last credential given, by this chain or any copy of it; nil before the first,
  /// and once a refresh finds none to give.
  public var lastSource: String? { answered.source }

  /// A plain chain keeps no refusals: a refused value is not sent again only if its source forgets it.
  /// ``RejectedCredentials`` makes the chain that does keep them.
  public init(_ sources: [any CredentialSource], logger: Logger = Logger(label: "cerebryte.agent")) {
    self.init(sources, logger: logger, refused: nil)
  }

  init(_ sources: [any CredentialSource], logger: Logger, refused: RefusedValues?) {
    self.sources = sources
    self.logger = logger
    self.refused = refused
  }

  /// The credential of the first source that answers; `.noCredential` when none does.
  public func credential(for provider: String) async throws(ProviderError) -> Credential {
    guard let credential = try await firstAnswer(for: provider) else { throw .noCredential }
    return credential
  }

  /// Tells the chain that the provider refused `rejected`, and asks no source for another: its source forgets it,
  /// and a chain that keeps refused values passes the value over from then on, from whichever source gives it.
  public func reject(_ rejected: Credential, for provider: String) async {
    // Kept first, so that a request asking meanwhile already passes it over.
    refused?.insert(rejected)
    for source in sources where source.name == rejected.source {
      await source.invalidate(for: provider)
    }
  }

  /// Whether the provider has refused `credential`'s value; never, in a chain that keeps no refusals.
  func hasRefused(_ credential: Credential) -> Bool { refused?.contains(credential) == true }

  /// Names no source as the last to answer, after the provider refused the credential it gave.
  func forgetLastSource() { answered.note(nil) }

  /// Another credential after the provider refused `rejected`: the refusal is told as by ``reject(_:for:)``, and
  /// the sources are asked again, once. `nil` when none answers, or when the answer is the refused credential
  /// again.
  public func refresh(after rejected: Credential, for provider: String) async throws(ProviderError)
    -> Credential?
  {
    await reject(rejected, for: provider)
    guard let fresh = try await firstAnswer(for: provider),
      fresh.source != rejected.source || fresh.kind.value != rejected.kind.value
    else {
      answered.note(nil)
      return nil
    }
    return fresh
  }

  /// A source that throws ends the search, so a broken source is never passed over for a less preferred
  /// credential. Its error is passed on if a provider's, else it reads as `.noCredential`.
  private func firstAnswer(for provider: String) async throws(ProviderError) -> Credential? {
    for source in sources {
      do {
        guard let credential = try await source.credential(for: provider) else { continue }
        // A refused value answers as none would, so the search moves on.
        guard !hasRefused(credential) else { continue }
        answered.note(credential.source)
        return credential
      } catch is CancellationError {
        // The request was interrupted while the source answered: not a failure of the source.
        throw .noCredential
      } catch {
        // The error itself is not logged: it may hold what the source read.
        logger.warning(
          "tui_credential_source_failed", metadata: ["provider": "\(provider)", "source": "\(source.name)"])
        throw error as? ProviderError ?? .noCredential
      }
    }
    return nil
  }

  public var customMirror: Mirror { Mirror(self, children: ["sources": sources.map(\.name)]) }
}

/// The source of the last credential a chain gave.
private final class LastAnswer: Sendable {
  private let name = Mutex<String?>(nil)

  var source: String? { name.withLock { $0 } }

  func note(_ source: String?) { name.withLock { $0 = source } }
}

/// `ANTHROPIC_API_KEY` from the environment it is given, as an API key for the `anthropic` provider.
public struct EnvironmentCredentialSource: CredentialSource {
  private static let sourceName = "environment"
  public let name = sourceName
  /// Made once, so the raw value is kept only inside a redacting credential.
  private let anthropic: Result<Credential, CredentialError>?

  public init(variables: [String: String]) {
    let key = variables["ANTHROPIC_API_KEY"] ?? ""
    anthropic =
      key.isEmpty
      ? nil
      : Result { () throws(CredentialError) in try Credential(kind: .apiKey(key), source: Self.sourceName) }
  }

  public func credential(for provider: String) async throws -> Credential? {
    guard provider == "anthropic" else { return nil }
    return try anthropic?.get()
  }

  /// The environment does not change while the process runs, so there is nothing to forget.
  public func invalidate(for provider: String) async {}
}

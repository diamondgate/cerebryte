#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Why a key could not be loaded, as a process that keeps the key it loads must know it: whether a later load may
/// succeed.
///
/// - **Transient**: a system call failed with `EMFILE` or `ENFILE` (no descriptor free), `EINTR` (interrupted),
///   `EAGAIN` (try again), `ENOMEM` (no memory) or `EIO` (a read error). Nothing is wrong with the key, and the same
///   load may succeed once the condition passes.
/// - **Definite**: everything else. The key is missing (`ENOENT`), malformed, or not the key pinned; its file is
///   refused for what it is (another owner, permissions that let others in, a link or not a regular file) or cannot
///   be opened under its permissions (`EACCES`, `EPERM`); or the Secure Enclave refused it. None of these passes by
///   itself: an operator puts it right. An errno not listed as transient is definite.
///
/// `cause` is drawn from a closed set, never from the path or the key: the errno's name (`errno_<n>` for one not
/// named here) or the refusal's own name.
public enum KeyLoadFailure: Equatable, Sendable {
  case transient(cause: String)
  case definite(cause: String)

  public init(errno code: Int32) {
    let cause = Self.name(of: code)
    switch code {
    case EMFILE, ENFILE, EINTR, EAGAIN, ENOMEM, EIO: self = .transient(cause: cause)
    default: self = .definite(cause: cause)
    }
  }

  public var isTransient: Bool { if case .transient = self { true } else { false } }

  public var cause: String {
    switch self {
    case .transient(let cause), .definite(let cause): cause
    }
  }

  private static func name(of code: Int32) -> String {
    switch code {
    case EMFILE: "EMFILE"
    case ENFILE: "ENFILE"
    case EINTR: "EINTR"
    case EAGAIN: "EAGAIN"
    case ENOMEM: "ENOMEM"
    case EIO: "EIO"
    case ENOENT: "ENOENT"
    case EACCES: "EACCES"
    case EPERM: "EPERM"
    default: "errno_\(code)"
    }
  }
}

/// An error of loading a key that says which ``KeyLoadFailure`` it is.
public protocol KeyLoadError: Error {
  var keyLoadFailure: KeyLoadFailure { get }
}

extension SigningKeyFileError: KeyLoadError {
  public var keyLoadFailure: KeyLoadFailure {
    switch self {
    case .io(let code): KeyLoadFailure(errno: code)
    case .insecurePermissions: .definite(cause: "insecure_permissions")
    case .wrongOwner: .definite(cause: "wrong_owner")
    case .notARegularFile: .definite(cause: "not_a_regular_file")
    case .malformed: .definite(cause: "malformed")
    case .alreadyExists: .definite(cause: "already_exists")
    }
  }
}

import CerebryteAgent
import Darwin
import Foundation
import Synchronization

/// The access token of the operator's `ant` sign-in, for the `anthropic` provider: what
/// `ant auth print-credentials --access-token` prints, kept in memory until the provider refuses it.
final class AntSource: CredentialSource {
  private static let sourceName = "ant"
  let name = sourceName
  /// What `ant` needs to find its sign-in and reach the API through a proxy, passed on only when set. Nothing else
  /// is: given `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN`, `ant` would answer with that instead of its sign-in.
  static let passedVariables = [
    "PATH", "HOME", "XDG_CONFIG_HOME", "ANTHROPIC_PROFILE", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
  ]
  private static let arguments = ["auth", "print-credentials", "--access-token"]

  private let variables: [String: String]
  private let timeout: Duration
  private let token = Mutex<Credential?>(nil)

  init(variables: [String: String], timeout: Duration = .seconds(10)) {
    self.variables = variables.filter { Self.passedVariables.contains($0.key) }
    self.timeout = timeout
  }

  /// The token, from memory once `ant` has given one. `nil` when `ant` is not on `PATH`, or exits non-zero
  /// printing nothing, as it does signed out. Anything else that is not one token on one line is a throw, which
  /// names no part of what was printed.
  func credential(for provider: String) async throws -> Credential? {
    guard provider == "anthropic" else { return nil }
    if let kept = token.withLock({ $0 }) { return kept }
    guard let ant = Self.ant(onPath: variables["PATH"]) else { return nil }
    let ran = try await ChildProcess.run(ant, Self.arguments, environment: variables, timeout: timeout)
    if ran.status != 0, ran.stdout.isEmpty { return nil }
    guard ran.status == 0 else { throw AntFailure.exited(ran.status) }
    var printed = ran.stdout
    if printed.last == UInt8(ascii: "\n") { printed.removeLast() }
    // Anything but visible ASCII, a second line among it, is refused by the credential.
    let credential = try Credential(kind: .bearer(String(decoding: printed, as: UTF8.self)), source: name)
    token.withLock { $0 = credential }
    return credential
  }

  func invalidate(for provider: String) async {
    token.withLock { $0 = nil }
  }

  /// The first executable regular file named `ant` in an absolute directory of `path`: a relative one would be
  /// looked up from wherever the client was started.
  static func ant(onPath path: String?) -> String? {
    for directory in (path ?? "").split(separator: ":") where directory.hasPrefix("/") {
      let candidate = "\(directory)/ant"
      var info = stat()
      guard stat(candidate, &info) == 0, info.st_mode & S_IFMT == S_IFREG, access(candidate, X_OK) == 0 else {
        continue
      }
      return candidate
    }
    return nil
  }
}

/// `ant` answered, but not with a token. It names no part of what it printed.
enum AntFailure: Error, Equatable, CustomStringConvertible {
  /// It exited with this status, printing something.
  case exited(Int32)

  var description: String {
    switch self {
    case .exited(let status): "ant_failed: exit status \(status)"
    }
  }
}

import CerebryteAgent
import CerebryteMetrics
import Darwin
import Foundation
import Logging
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
    "https_proxy", "http_proxy", "no_proxy",
  ]
  private static let arguments = ["auth", "print-credentials", "--access-token"]

  private let variables: [String: String]
  private let timeout: Duration
  private let logger: Logger
  private let token = Mutex<Credential?>(nil)
  private let groups: ChildGroups
  private let timeoutLogged = Atomic(false)
  private let heldLogged = Atomic(false)
  private let notStartedLogged = Atomic(false)
  private let leftRunningLogged = Atomic(false)
  private let notReapedLogged = Atomic(false)
  private let notExitedLogged = Atomic(false)
  /// Told of every event it warns of, though each is logged only the first time.
  private let counted: @Sendable (AntEventLabel) -> Void

  init(
    variables: [String: String], timeout: Duration = .seconds(10), logger: Logger,
    groups: ChildGroups = .running, counted: @escaping @Sendable (AntEventLabel) -> Void = { _ in }
  ) {
    self.variables = variables.filter { Self.passedVariables.contains($0.key) }
    self.timeout = timeout
    self.logger = logger
    self.groups = groups
    self.counted = counted
  }

  /// The token, from memory once `ant` has given one. `nil` when `ant` is not on `PATH`, exits non-zero printing
  /// nothing, as it does signed out, or has not answered within the timeout, so the chain moves on. Anything else
  /// that is not one token on one line is a throw, which names no part of what was printed.
  func credential(for provider: String) async throws -> Credential? {
    guard provider == "anthropic" else { return nil }
    if let kept = token.withLock({ $0 }) { return kept }
    guard let ant = Self.ant(onPath: variables["PATH"]) else { return nil }
    let ran: (status: Int32, stdout: Data, outputHeld: Bool)
    do throws(ChildProcessFailure) {
      ran = try await ChildProcess.run(
        ant, Self.arguments, environment: variables, timeout: timeout, groups: groups,
        leftRunning: { [self] members in logLeftRunning(members) },
        finishedOff: { [counted] in counted(.swept) }, notReaped: { [self] in logNotReaped() },
        notExited: { [self] in logNotExited() })
    } catch {
      guard error != .canceled else { throw CancellationError() }
      // Every slot held, as by what earlier runs left still running, or no process to be had.
      if error == .cannotStart(EAGAIN) {
        counted(.notStarted)
        if !notStartedLogged.exchange(true, ordering: .relaxed) { logger.warning("tui_ant_not_started") }
      }
      guard error == .timedOut else { throw error }
      counted(.timedOut)
      if !timeoutLogged.exchange(true, ordering: .relaxed) {
        logger.warning(
          "tui_ant_timed_out", metadata: ["timeout_milliseconds": "\(Int(timeout / .milliseconds(1)))"])
      }
      return nil
    }
    // Names nothing of the process left or what it printed.
    if ran.outputHeld {
      counted(.outputHeld)
      if !heldLogged.exchange(true, ordering: .relaxed) { logger.warning("tui_ant_output_held") }
    }
    if ran.status != 0, ran.stdout.isEmpty { return nil }
    guard ran.status == 0 else { throw AntFailure.exited(ran.status) }
    var printed = ran.stdout
    if printed.last == UInt8(ascii: "\n") { printed.removeLast() }
    // Anything but visible ASCII, a second line among it, is refused by the credential.
    let credential = try Credential(kind: .bearer(String(decoding: printed, as: UTF8.self)), source: name)
    token.withLock { $0 = credential }
    return credential
  }

  /// Counts that killing `ant`, and the sweep after it, left `members` processes running in its group, and logs it,
  /// once. Names nothing of them.
  private func logLeftRunning(_ members: Int) {
    counted(.leftRunning)
    guard !leftRunningLogged.exchange(true, ordering: .relaxed) else { return }
    logger.warning("tui_ant_left_running", metadata: ["members": "\(members)"])
  }

  /// Logs, once, that an exited `ant`, or the leader of a group it left, was still not reaped at the reap's limit,
  /// and so stays a zombie until the client exits. Not counted: no reap of a child seen to exit should give up.
  private func logNotReaped() {
    guard !notReapedLogged.exchange(true, ordering: .relaxed) else { return }
    logger.warning("tui_ant_not_reaped")
  }

  /// Counts that a killed `ant` had still not exited when the client stopped waiting for it, and logs it, once: its
  /// group stays held, for the client's quit to kill. Names nothing of it.
  private func logNotExited() {
    counted(.notExited)
    guard !notExitedLogged.exchange(true, ordering: .relaxed) else { return }
    logger.warning(
      "tui_ant_not_exited",
      metadata: ["wait_milliseconds": "\(Int(groups.exitWaitLimit / .milliseconds(1)))"])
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

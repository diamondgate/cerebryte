import CerebryteAgent
import CerebryteTerminal
import Dispatch
import Logging
import Synchronization

/// Runs each tool call of a conversation as one invocation of the client, holding the state directory only for as
/// long as the call lasts, so that other `cerebryte` commands can run beside the conversation.
struct ToolInvocations: Sendable {
  /// Where the client database is opened and released: opening waits for another process's lock, and closing may
  /// sync to disk, so neither runs on Swift's cooperative pool.
  private static let stateQueue = DispatchQueue(label: "cerebryte.tool-invocations.state")

  private let global: GlobalOptions
  /// What each call runs with: the one given, its terminal and its wait for the state lock replaced.
  let environment: Environment
  private let logger: Logger
  private let busyRetries: Int
  private let busyPause: Duration

  /// - Parameters:
  ///   - stateLockWaitMilliseconds: how long each try to open waits for another process's lock: short, as the
  ///     operator is waiting and ``read(_:)`` tries again.
  ///   - stderrLines: given each line a call writes to standard error, made safe for the terminal. What it writes
  ///     to standard output is dropped.
  init(
    global: GlobalOptions, environment: Environment, logger: Logger, busyRetries: Int = 3,
    busyPause: Duration = .milliseconds(200), stateLockWaitMilliseconds: Int32 = 250,
    stderrLines: @escaping @Sendable (String) -> Void = { _ in }
  ) {
    var environment = environment
    environment.terminal = CapturingTerminal(stderrLines: stderrLines)
    environment.stateLockWaitMilliseconds = stateLockWaitMilliseconds
    self.global = global
    self.environment = environment
    self.logger = logger
    self.busyRetries = busyRetries
    self.busyPause = busyPause
  }

  /// Runs `body`, which changes nothing, trying again while another command holds the state directory.
  func read<T>(_ body: (Invocation) async throws(Failure) -> T) async -> Result<T, Failure> {
    await run(retrying: busyRetries, body)
  }

  /// Runs `body`, which changes state, with one attempt to open the state directory: nothing is signed without it,
  /// and nothing is tried twice. `body` checks for cancellation again before it sends.
  func change<T>(_ body: (Invocation) async throws(Failure) -> T) async -> Result<T, Failure> {
    await run(retrying: 0, body)
  }

  private func run<T>(
    retrying retries: Int, _ body: (Invocation) async throws(Failure) -> T
  ) async -> Result<T, Failure> {
    let result = await attempt(retrying: retries, body)
    // The model is told in the tool result; the operator, who has to act on it, as the CLI tells them.
    if case .failure(let failure) = result, failure.token == "client_roster_stale" {
      environment.terminal.write(
        "cerebryte: \(failure.message(coordinator: global.coordinator))\n", to: .error)
    }
    return result
  }

  private func attempt<T>(
    retrying retries: Int, _ body: (Invocation) async throws(Failure) -> T
  ) async -> Result<T, Failure> {
    var remaining = retries
    var opened = await open()
    while remaining > 0, !Task.isCancelled, case .failure(let failure) = opened,
      failure.token == "state_directory_busy"
    {
      remaining -= 1
      // Cut short only by cancellation, checked next.
      try? await environment.sleeper.sleep(for: busyPause)
      if !Task.isCancelled { opened = await open() }
    }
    switch opened {
    case .failure(let failure):
      return .failure(Task.isCancelled ? Self.interrupted : failure)
    case .success(let held):
      let result = await use(held, body)
      await Self.onStateQueue { held.release() }
      return result
    }
  }

  /// A function of its own, so that no reference to the invocation outlives it.
  private func use<T>(
    _ held: HeldInvocation, _ body: (Invocation) async throws(Failure) -> T
  ) async -> Result<T, Failure> {
    await held.invocation.closing { (invocation) async throws(Failure) -> T in
      guard !Task.isCancelled else { throw Self.interrupted }
      return try await body(invocation)
    }
  }

  static var interrupted: Failure {
    .local("interrupted: the call was interrupted before anything was sent")
  }

  private func open() async -> Result<HeldInvocation, Failure> {
    await Self.onStateQueue {
      Result { () throws(Failure) in
        HeldInvocation(try Invocation.open(global, in: environment, logger: logger))
      }
    }
  }

  private static func onStateQueue<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
    await withCheckedContinuation { continuation in
      stateQueue.async { continuation.resume(returning: body()) }
    }
  }
}

/// The one lasting reference to a call's invocation, and through it to the client database, so that both are
/// released where ``release()`` is called.
private final class HeldInvocation: Sendable {
  private let held: Mutex<Invocation?>

  init(_ invocation: Invocation) { held = Mutex(invocation) }

  /// Not to be read after ``release()``.
  var invocation: Invocation {
    guard let invocation = held.withLock({ $0 }) else {
      preconditionFailure("an invocation read after its release")
    }
    return invocation
  }

  func release() { held.withLock { $0 = nil } }
}

/// The terminal of a tool call. A command's standard output is for a shell, and is dropped.
private struct CapturingTerminal: Terminal {
  let stderrLines: @Sendable (String) -> Void

  func write(_ text: String, to stream: Stream) {
    guard stream == .error else { return }
    for line in text.unicodeScalars.split(separator: "\n") {
      stderrLines(SafeText.printable(String(line)))
    }
  }

  func readLine() -> String? { nil }
}

/// What a tool call that failed tells the conversation.
enum ToolFailure {
  /// - Parameters:
  ///   - sent: whether a signed request that changes state may have left the client; false for a read.
  ///   - jobID: the job the request concerned, named when its outcome is unknown.
  static func outcome(for failure: Failure, sent: Bool, jobID: String? = nil) -> ToolOutcome {
    switch failure {
    case .noted(let failure, _): outcome(for: failure, sent: sent, jobID: jobID)
    // With a status, the coordinator's own answer: it says the request was not carried out.
    case .refused(let reason, .some): .refused(reason: reason)
    case .outcomeUnknown, .waitEnded: .outcomeUnknown(jobID: jobID)
    // Raised here, before anything was sent, whatever the caller knows.
    case _ where failure.token == "client_roster_stale":
      .refused(
        reason: "the client's roster is out of date; run any cerebryte command after the coordinator "
          + "publishes")
    case .local: .refused(reason: failure.token)
    // The session reports every failure after a request frame left as an unknown outcome, so this one came before
    // any request left, even one that was about to.
    case .unreachable: .refused(reason: failure.token)
    // The failures left are raised before a send; `sent` guards against one that is not.
    case _ where sent: .outcomeUnknown(jobID: jobID)
    case .readUnanswered: .refused(reason: Failure.unreachable.token)
    case .refused, .usage: .refused(reason: failure.token)
    }
  }
}

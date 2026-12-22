import CerebryteAgent
import Dispatch
import Logging

/// Runs each tool call of a conversation as one invocation of the client, holding the state directory only for as
/// long as the call lasts, so that other `cerebryte` commands can run beside the conversation.
struct ToolInvocations: Sendable {
  private let global: GlobalOptions
  private let environment: Environment
  private let logger: Logger
  private let busyRetries: Int
  private let busyPause: Duration

  init(
    global: GlobalOptions, environment: Environment, logger: Logger, busyRetries: Int = 3,
    busyPause: Duration = .milliseconds(200)
  ) {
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
    var remaining = retries
    var opened = await open()
    while remaining > 0, case .failure(let failure) = opened, failure.token == "state_directory_busy" {
      remaining -= 1
      // Cut short only by cancellation, which is checked once the directory opens.
      try? await environment.sleeper.sleep(for: busyPause)
      opened = await open()
    }
    switch opened {
    case .failure(let failure):
      return .failure(failure)
    case .success(let invocation):
      return await invocation.closing { (invocation) async throws(Failure) -> T in
        guard !Task.isCancelled else {
          throw .local("interrupted: the call was interrupted before anything was sent")
        }
        return try await body(invocation)
      }
    }
  }

  /// Opens off Swift's cooperative pool: it blocks while another process holds the directory.
  private func open() async -> Result<Invocation, Failure> {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(
          returning: Result { () throws(Failure) in
            try Invocation.open(global, in: environment, logger: logger)
          })
      }
    }
  }
}

/// What a tool call that failed tells the conversation.
enum ToolFailure {
  /// - Parameter sent: whether a signed request that changes state may have left the client; false for a read.
  static func outcome(for failure: Failure, sent: Bool) -> ToolOutcome {
    switch failure {
    case .noted(let failure, _): outcome(for: failure, sent: sent)
    // With a status, the coordinator's own answer: it says the request was not carried out.
    case .refused(let reason, .some): .refused(reason: reason)
    case .outcomeUnknown, .waitEnded: .outcomeUnknown
    case _ where sent: .outcomeUnknown
    case .readUnanswered, .unreachable: .refused(reason: Failure.unreachable.token)
    case .refused, .local, .usage: .refused(reason: failure.token)
    }
  }
}

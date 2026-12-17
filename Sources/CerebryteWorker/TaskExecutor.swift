import CerebryteJobs

/// Runs the task of a started attempt. Only first-party tasks run: the built-in diagnostic task, in-process.
public protocol TaskExecutor: Sendable {
  /// Runs `task` to its exit code. Cancellation stops it: the run then throws `CancellationError` promptly.
  func run(_ task: JobTask) async throws -> Int64
}

/// The built-in diagnostic task: waits its `run_seconds`, cancellably, then reports its `exit_code`. No network,
/// files or processes, so nothing outlives the worker.
public struct DiagnosticExecutor: TaskExecutor {
  private let clock: any Clock<Duration>

  public init(clock: any Clock<Duration>) { self.clock = clock }

  public func run(_ task: JobTask) async throws -> Int64 {
    guard case .diagnostic(let diagnostic) = task else { throw UnsupportedTask(kind: task.kind) }
    try await clock.sleep(for: .seconds(diagnostic.runSeconds))
    return diagnostic.exitCode
  }
}

/// A task this executor does not run; admission refuses such jobs, so this is never the job's fault.
public struct UnsupportedTask: Error, Equatable {
  public let kind: String
}

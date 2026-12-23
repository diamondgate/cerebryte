import Foundation

/// Runs calls that block, such as `waitpid`, a terminal read or a keychain call waiting on the operator's answer to
/// macOS's access prompt, on a dispatch queue, never on a thread of Swift's shared pool: one held there would stop
/// other tasks in the process. Concurrent, so that one call waited for holds up no other.
enum Blocking {
  private static let queue = DispatchQueue(label: "cerebryte.blocking", attributes: .concurrent)

  static func run<Value: Sendable, Thrown: Error>(
    _ body: @escaping @Sendable () throws(Thrown) -> Value
  ) async throws(Thrown) -> Value {
    let result = await withCheckedContinuation {
      (continuation: CheckedContinuation<Result<Value, Thrown>, Never>) in
      queue.async { continuation.resume(returning: Result { () throws(Thrown) in try body() }) }
    }
    return try result.get()
  }
}

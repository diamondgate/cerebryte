import CerebryteStorage
import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Why a reset could not be handed over, or taken up.
public enum ClockResetHandoffError: Error, Equatable, Sendable, CustomStringConvertible {
  case storage(StorageError)
  /// A reset handed over earlier is still waiting for the worker to take it up.
  case waiting
  /// Larger than any reset: removed unread.
  case tooLarge

  public var description: String {
    switch self {
    case .storage(let error): "clock reset handoff: \(error)"
    case .waiting: "a clock reset handed over earlier is still waiting for the worker to take it up"
    case .tooLarge: "larger than any clock reset"
    }
  }
}

/// A signed `clock-reset` handed to the worker by `cerebryte-worker clock-reset`, for a worker that cannot reach a
/// coordinator to relay one (docs/spec/time.md, "Reset"): one file in the state directory, mode 0600, written whole
/// and never replaced. The worker takes it up at its next check, every 15 s, or as it starts, removes it, and
/// applies it under the same checks as a relayed one: the file carries no authority, the reset's signatures do.
public struct ClockResetHandoff: Sendable {
  public static let name = "clock-reset.object"
  /// The largest reset taken up: far above a real one, a few kilobytes.
  public static let limit = 64 << 10

  let stateDirectory: String

  public init(stateDirectory: String) { self.stateDirectory = stateDirectory }

  var path: String { "\(stateDirectory)/\(Self.name)" }

  /// Leaves `object` for the worker; refused while another waits.
  public func handOff(_ object: Data) throws(ClockResetHandoffError) {
    do {
      try OwnerOnlyPath.checkDirectory(stateDirectory)
      try OwnerOnlyPath.writeNew(path, contents: object)
    } catch .io(path: _, errno: EEXIST) {
      throw .waiting
    } catch {
      throw .storage(error)
    }
  }

  /// Whether a reset waits to be taken up.
  public var isWaiting: Bool {
    var info = stat()
    return lstat(path, &info) == 0
  }

  /// The reset waiting, removed; nil when none is. One larger than ``limit`` is removed unread. One that fails the
  /// file's checks, such as one other users could write, is left where it is.
  func take() throws(ClockResetHandoffError) -> Data? {
    let contents: Data?
    do {
      contents = try OwnerOnlyPath.contents(of: path, limit: Self.limit)
    } catch .io(path: _, errno: ENOENT) {
      return nil
    } catch {
      throw .storage(error)
    }
    guard unlink(path) == 0 || errno == ENOENT else { throw .storage(.io(path: path, errno: errno)) }
    guard let contents else { throw .tooLarge }
    return contents
  }

  /// Waits up to `timeout` for the worker to take the reset up; false when it is still waiting.
  public func awaitTakenUp(
    within timeout: Duration, polling interval: Duration, clock: some Clock<Duration>
  ) async -> Bool {
    let deadline = clock.now.advanced(by: timeout)
    while isWaiting {
      guard clock.now < deadline else { return false }
      do {
        try await clock.sleep(for: interval)
      } catch {
        return !isWaiting
      }
    }
    return true
  }
}

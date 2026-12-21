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

  /// Why the file could not be read, for the log: a stable token.
  var reason: String {
    switch self {
    case .storage(.wrongOwner): "wrong_owner"
    case .storage(.insecurePermissions): "insecure_permissions"
    case .storage(.notARegularFile): "not_a_regular_file"
    case .storage(.symbolicLinkInPath): "symbolic_link_in_path"
    case .storage(.io): "io_error"
    case .storage: "storage_error"
    case .waiting: "waiting"
    case .tooLarge: "too_large"
    }
  }
}

/// A reset waiting, as read: the object, and which file held it, so that only that file is removed.
struct HandedOver: Sendable {
  let object: Data
  let identity: OwnerOnlyPath.FileIdentity
}

/// A signed `clock-reset` handed to the worker by `cerebryte-worker clock-reset`, for a worker that cannot reach a
/// coordinator to relay one (docs/spec/time.md, "Delivery"): one file in the state directory, mode 0600, written
/// whole and never replaced. The worker takes it up at its next check, every 15 s, or as it starts, and applies it
/// under the same checks as a relayed one: the file carries no authority, the reset's signatures do. It is removed
/// once applied or refused for good, and kept through a refusal that passes by itself.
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

  /// The reset waiting, left in place; nil when none is. One larger than ``limit`` is removed unread. One that
  /// fails the file's checks, such as one other users could write, is left where it is.
  func read() throws(ClockResetHandoffError) -> HandedOver? {
    let read: (contents: Data?, identity: OwnerOnlyPath.FileIdentity)
    do {
      read = try OwnerOnlyPath.contentsAndIdentity(of: path, limit: Self.limit)
    } catch .io(path: _, errno: ENOENT) {
      return nil
    } catch {
      throw .storage(error)
    }
    guard let contents = read.contents else {
      try remove(read.identity)
      throw .tooLarge
    }
    return HandedOver(object: contents, identity: read.identity)
  }

  /// Removes the reset `handedOver` read, once applied or refused for good; a reset handed over in its place since
  /// is left waiting.
  func remove(_ handedOver: HandedOver) throws(ClockResetHandoffError) {
    try remove(handedOver.identity)
  }

  private func remove(_ identity: OwnerOnlyPath.FileIdentity) throws(ClockResetHandoffError) {
    do {
      try OwnerOnlyPath.remove(path, ifStill: identity)
    } catch {
      throw .storage(error)
    }
  }

  /// How old a file left beside the reset must be for the worker to remove it at start: a hand-over writes it,
  /// syncs it and links it into place within moments, so a younger one may be a hand-over still under way.
  static let leftoverAge: TimeInterval = 60

  /// Removes what a hand-over a crash interrupted left beside the file, last written by `cutoff`: written aside
  /// first and linked into place whole, it never became the reset. Run as the worker starts.
  func removeLeftovers(writtenBy cutoff: Date) {
    let prefix = ".\(Self.name)."
    let names = (try? FileManager.default.contentsOfDirectory(atPath: stateDirectory)) ?? []
    for name in names where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
      let path = "\(stateDirectory)/\(name)"
      let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
      if let written, written <= cutoff { unlink(path) }
    }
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

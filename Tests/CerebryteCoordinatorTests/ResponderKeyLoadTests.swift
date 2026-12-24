import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteCoordinator

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// The coordinator's key, loaded for the first session it answers (docs/operations.md, "The coordinator's identity"):
// a load that failed for a reason that passes is tried again a second later, and a key that is wrong stays unusable.

private let keyUnusable = SessionUnavailable(reason: "key_unusable")

/// Throws `failures` in turn, one a load, then loads `key`; counts every load.
private final class ScriptedKeyLoader: Sendable {
  private let failures: Mutex<[any Error]>
  private let loads = Mutex(0)
  private let key: any CompositeSigningKey

  init(_ key: any CompositeSigningKey, failing failures: [any Error]) {
    self.key = key
    self.failures = Mutex(failures)
  }

  var count: Int { loads.withLock { $0 } }

  func load() throws -> any CompositeSigningKey {
    loads.withLock { $0 += 1 }
    if let failure = failures.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw failure }
    return key
  }
}

/// A clock that counts its readings.
private final class CountingClock: VerifyingClock {
  private let clock: ManualClock
  private let readings = Mutex(0)

  init(_ clock: ManualClock) { self.clock = clock }

  var count: Int { readings.withLock { $0 } }

  func now() -> Date {
    readings.withLock { $0 += 1 }
    return clock.now()
  }
}

private func responder(
  _ scene: ServedScene, log: CapturedLog = CapturedLog(), clock: (any VerifyingClock)? = nil,
  loadKey: @escaping ResponderIdentity.KeyLoader
) -> ResponderIdentity {
  ResponderIdentity(
    queue: scene.coordinator.queue, loadKey: loadKey, clock: clock ?? scene.fleet.clock,
    logger: Logger(label: "test") { _ in log })
}

private func failures(_ scene: ServedScene) -> [[String: String]: Double] {
  scene.coordinator.queue.metrics.series(MetricCatalog.coordinatorKeyLoadFailuresTotal)
}

/// A session refused as the key could not be loaded for want of descriptors is followed, a second later, by one
/// that opens.
@Test(.timeLimit(.minutes(1))) func aKeyThatFailedToLoadForWantOfDescriptorsServesALaterSession() async throws
{
  let scene = try await ServedScene()
  let log = CapturedLog()
  let loader = ScriptedKeyLoader(
    scene.fleet.key(SessionScene.coordinatorID), failing: [SigningKeyFileError.io(errno: EMFILE)])
  try await scene.coordinator.application(log: log, responderKey: { _ in try loader.load() }).test(.router) {
    client in
    let refused = try await client.post("/sessions", try scene.initiator().hello)
    #expect(refused.status == .serviceUnavailable)
    #expect(refused.problem?.reason == "session_unavailable")
    scene.fleet.clock.advance(by: 1)
    _ = try await client.openSession(try scene.initiator())
  }
  #expect(loader.count == 2)
  #expect(log.lines("session_refused").map { $0["reason"]?.description } == ["key_unusable"])
}

/// Each failure that passes by itself leaves the key to be loaded again, at most once a second, since anyone can ask
/// for a session; once loaded it is kept.
@Test(.timeLimit(.minutes(1)), arguments: [EMFILE, ENFILE, EINTR, EAGAIN, ENOMEM, EIO])
func aKeyThatFailedToLoadForAReasonThatPassesIsLoadedAgain(code: Int32) async throws {
  let scene = try await ServedScene()
  let loader = ScriptedKeyLoader(
    scene.fleet.key(SessionScene.coordinatorID), failing: [SigningKeyFileError.io(errno: code)])
  let responder = responder(scene) { _ in try loader.load() }
  await #expect(throws: keyUnusable) { try await responder.current() }
  await #expect(throws: keyUnusable) { try await responder.current() }
  #expect(loader.count == 1)
  scene.fleet.clock.advance(by: 1)
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  scene.fleet.clock.advance(by: 60)
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  #expect(loader.count == 2)
  #expect(failures(scene) == [["reason": "transient"]: 1])
}

/// A malformed key file is loaded once: the key stays unusable, even once the right key is put in its place, until
/// the coordinator restarts. The failure is counted and logged by its kind and cause, never with the file's path.
@Test(.timeLimit(.minutes(1))) func aMalformedKeyStaysUnusable() async throws {
  let scene = try await ServedScene()
  let directory = try TemporaryDirectory()
  let path = NodeKeyFile.path(in: directory.path)
  let malformed = Data("cerebryte-node-key-v1\n".utf8) + Data(repeating: 7, count: 32)
  #expect(
    FileManager.default.createFile(atPath: path, contents: malformed, attributes: [.posixPermissions: 0o600]))
  let loads = Mutex(0)
  let log = CapturedLog()
  let responder = responder(scene, log: log) { _ in
    loads.withLock { $0 += 1 }
    return try NodeKeyFile.load(at: path)
  }
  await #expect(throws: keyUnusable) { try await responder.current() }
  try FileManager.default.removeItem(atPath: path)
  try scene.fleet.key(SessionScene.coordinatorID).writeAsNodeKey(in: directory.path)
  scene.fleet.clock.advance(by: 60)
  await #expect(throws: keyUnusable) { try await responder.current() }
  #expect(loads.withLock { $0 } == 1)
  #expect(failures(scene) == [["reason": "definite"]: 1])
  let lines = log.all.filter { $0.1 == "coordinator_key_load_failed" }
  #expect(lines.map(\.0) == [.error])
  #expect(
    lines.map { $0.2.mapValues(\.description) } == [
      ["node_id": SessionScene.coordinatorID, "reason": "definite", "cause": "malformed"]
    ])
  #expect(
    !log.all.contains { $0.1.contains(directory.path) || $0.2.values.contains { "\($0)".contains(path) } })
}

/// A failure that passes is logged as a warning, by its errno's name; a key that is not the one pinned, as an error.
@Test(.timeLimit(.minutes(1))) func everyFailedLoadIsCountedAndLoggedByItsKindAndCause() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let loader = ScriptedKeyLoader(scene.fleet.key(Fleet.mac), failing: [SigningKeyFileError.io(errno: EINTR)])
  let responder = responder(scene, log: log) { _ in try loader.load() }
  await #expect(throws: keyUnusable) { try await responder.current() }
  scene.fleet.clock.advance(by: 1)
  await #expect(throws: keyUnusable) { try await responder.current() }
  scene.fleet.clock.advance(by: 1)
  await #expect(throws: keyUnusable) { try await responder.current() }
  #expect(loader.count == 2)
  #expect(failures(scene) == [["reason": "transient"]: 1, ["reason": "definite"]: 1])
  let lines = log.all.filter { $0.1 == "coordinator_key_load_failed" }
  #expect(lines.map(\.0) == [.warning, .error])
  #expect(
    lines.map { $0.2.mapValues(\.description) } == [
      ["node_id": SessionScene.coordinatorID, "reason": "transient", "cause": "EINTR"],
      ["node_id": SessionScene.coordinatorID, "reason": "definite", "cause": "key_not_pinned"],
    ])
}

/// Sessions that ask while the first load runs wait for it and take its outcome, rather than each loading the key.
/// Each reads the time as it decides, so once every one has, all are waiting on the one load.
@Test(.timeLimit(.minutes(1))) func concurrentFirstSessionsShareOneLoadThatFails() async throws {
  let scene = try await ServedScene()
  let clock = CountingClock(scene.fleet.clock)
  let loads = Mutex(0)
  let release = DispatchSemaphore(value: 0)
  let responder = responder(scene, clock: clock) { _ in
    loads.withLock { $0 += 1 }
    _ = release.wait(timeout: .now() + 20)
    throw SigningKeyFileError.io(errno: EMFILE)
  }
  let sessions = 8
  let refusals = try await withThrowingTaskGroup(of: SessionUnavailable?.self) { group in
    for _ in 0..<sessions {
      group.addTask {
        do throws(SessionUnavailable) {
          _ = try await responder.current()
          return nil
        } catch {
          return error
        }
      }
    }
    try await eventually { clock.count == sessions }
    release.signal()
    var refusals: [SessionUnavailable?] = []
    for try await refusal in group { refusals.append(refusal) }
    return refusals
  }
  #expect(refusals == Array(repeating: keyUnusable, count: sessions))
  #expect(loads.withLock { $0 } == 1)
  #expect(failures(scene) == [["reason": "transient"]: 1])
}

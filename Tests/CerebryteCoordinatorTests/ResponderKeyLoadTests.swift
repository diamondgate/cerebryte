import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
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
    logger: Logger(label: "test") { _ in log }, failureLogWindow: SessionSettings().refusalAlertWindowSeconds)
}

/// The metadata of each `coordinator_key_load_failed` line, with its level.
private func failureLines(_ log: CapturedLog) -> [(Logger.Level, [String: String])] {
  log.all.filter { $0.1 == "coordinator_key_load_failed" }.map { ($0.0, $0.2.mapValues(\.description)) }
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
  let lines = failureLines(log)
  #expect(lines.map(\.0) == [.error])
  #expect(
    lines.map(\.1) == [
      [
        "node_id": SessionScene.coordinatorID, "reason": "definite", "cause": "malformed", "suppressed": "0",
        "failures": "1",
      ]
    ])
  #expect(
    !log.all.contains { $0.1.contains(directory.path) || $0.2.values.contains { "\($0)".contains(path) } })
}

/// A failure that passes is logged as a warning, by its errno's name; a key that is not the one pinned, as an error.
/// Each line says how many loads failed so far, so the error after warnings not logged still tells of them.
@Test(.timeLimit(.minutes(1))) func everyFailedLoadIsCountedAndLoggedByItsKindAndCause() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let interrupted = Array(repeating: SigningKeyFileError.io(errno: EINTR), count: 2) as [any Error]
  let loader = ScriptedKeyLoader(scene.fleet.key(Fleet.mac), failing: interrupted)
  let responder = responder(scene, log: log) { _ in try loader.load() }
  for _ in 0..<3 {
    await #expect(throws: keyUnusable) { try await responder.current() }
    scene.fleet.clock.advance(by: 1)
  }
  await #expect(throws: keyUnusable) { try await responder.current() }
  #expect(loader.count == 3)
  #expect(failures(scene) == [["reason": "transient"]: 2, ["reason": "definite"]: 1])
  let lines = failureLines(log)
  #expect(lines.map(\.0) == [.warning, .error])
  #expect(
    lines.map(\.1) == [
      [
        "node_id": SessionScene.coordinatorID, "reason": "transient", "cause": "EINTR", "suppressed": "0",
        "failures": "1",
      ],
      [
        "node_id": SessionScene.coordinatorID, "reason": "definite", "cause": "key_not_pinned",
        "suppressed": "0", "failures": "3",
      ],
    ])
  #expect(log.all.filter { $0.1 == "coordinator_key_loaded" }.isEmpty)
}

/// Anyone can ask for a session, so a failure that goes on is logged once per cause per window, with the number not
/// logged since, though every one is counted; the load that ends it is logged once, with how many failed before it.
@Test(.timeLimit(.minutes(1))) func failuresThatGoOnAreLoggedOncePerWindowAndTheirEndOnce() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let failing = Array(repeating: SigningKeyFileError.io(errno: EMFILE), count: 4) as [any Error]
  let loader = ScriptedKeyLoader(scene.fleet.key(SessionScene.coordinatorID), failing: failing)
  let responder = responder(scene, log: log) { _ in try loader.load() }
  let window = SessionSettings().refusalAlertWindowSeconds
  for step in [1, 1, window - 2] {
    await #expect(throws: keyUnusable) { try await responder.current() }
    scene.fleet.clock.advance(by: TimeInterval(step))
  }
  await #expect(throws: keyUnusable) { try await responder.current() }
  scene.fleet.clock.advance(by: 1)
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  #expect(loader.count == 5)
  #expect(failures(scene) == [["reason": "transient"]: 4])
  #expect(
    failureLines(log).map(\.1) == [
      [
        "node_id": SessionScene.coordinatorID, "reason": "transient", "cause": "EMFILE", "suppressed": "0",
        "failures": "1",
      ],
      [
        "node_id": SessionScene.coordinatorID, "reason": "transient", "cause": "EMFILE", "suppressed": "2",
        "failures": "4",
      ],
    ])
  let recovered = log.all.filter { $0.1 == "coordinator_key_loaded" }
  #expect(recovered.map(\.0) == [.info])
  #expect(
    recovered.map { $0.2.mapValues(\.description) } == [
      ["node_id": SessionScene.coordinatorID, "failures": "4"]
    ])
}

/// A key loaded at the first try ends no failures, so it is not logged as their end.
@Test(.timeLimit(.minutes(1))) func aKeyLoadedAtTheFirstTryIsNotLoggedAsLoadedAfterFailures() async throws {
  let scene = try await ServedScene()
  let log = CapturedLog()
  let loader = ScriptedKeyLoader(scene.fleet.key(SessionScene.coordinatorID), failing: [])
  let responder = responder(scene, log: log) { _ in try loader.load() }
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  #expect(loader.count == 1)
  #expect(log.all.filter { $0.1 == "coordinator_key_loaded" }.isEmpty)
  #expect(failureLines(log).isEmpty)
}

/// A pin the store could not read is not held against the next session: it reads the store again at once.
@Test(.timeLimit(.minutes(1))) func aStoreThatCouldNotBeReadIsReadAgainByTheNextSession() async throws {
  let scene = try await ServedScene()
  let loader = ScriptedKeyLoader(scene.fleet.key(SessionScene.coordinatorID), failing: [])
  let responder = responder(scene) { _ in try loader.load() }
  try scene.coordinator.database.withConnection {
    try $0.run("ALTER TABLE coordinator_identity RENAME TO coordinator_identity_unreadable")
  }
  await #expect(throws: SessionUnavailable(reason: "store_unavailable")) { try await responder.current() }
  try scene.coordinator.database.withConnection {
    try $0.run("ALTER TABLE coordinator_identity_unreadable RENAME TO coordinator_identity")
  }
  #expect(try await responder.current().id == SessionScene.coordinatorID)
  #expect(loader.count == 1)
  #expect(failures(scene).isEmpty)
}

/// How long a load waits to be let go on: as long as the test waits for anything.
private let releaseWaitLimit = DispatchTimeInterval.seconds(Int(testWaitLimit.components.seconds))

/// Starts `sessions` sessions at once on `responder`, whose load waits on `release`, and lets the load go on only
/// once every one has read `clock`. Each reads the time as it decides, so by then all are waiting on the one load;
/// a session reads it again once the load is done, should the load stop waiting first. Should they not all read it in
/// time, the load is let go on all the same, so the test fails rather than waiting on it.
private func firstSessions(
  _ sessions: Int, of responder: ResponderIdentity, reading clock: CountingClock, release: DispatchSemaphore
) async throws -> [Result<String, SessionUnavailable>] {
  try await withThrowingTaskGroup(of: Result<String, SessionUnavailable>.self) { group in
    for _ in 0..<sessions {
      group.addTask {
        do throws(SessionUnavailable) {
          return .success(try await responder.current().id)
        } catch {
          return .failure(error)
        }
      }
    }
    do {
      try await eventually { clock.count >= sessions }
    } catch {
      release.signal()
      throw error
    }
    release.signal()
    var outcomes: [Result<String, SessionUnavailable>] = []
    for try await outcome in group { outcomes.append(outcome) }
    return outcomes
  }
}

/// Sessions that ask while the first load runs wait for it and take its key, rather than each loading it.
@Test(.timeLimit(.minutes(1))) func concurrentFirstSessionsShareOneLoad() async throws {
  let scene = try await ServedScene()
  let clock = CountingClock(scene.fleet.clock)
  let loads = Mutex(0)
  let release = DispatchSemaphore(value: 0)
  let key = scene.fleet.key(SessionScene.coordinatorID)
  let responder = responder(scene, clock: clock) { _ in
    loads.withLock { $0 += 1 }
    #expect(release.wait(timeout: .now() + releaseWaitLimit) == .success)
    return key
  }
  let sessions = 8
  let outcomes = try await firstSessions(sessions, of: responder, reading: clock, release: release)
  #expect(outcomes == Array(repeating: .success(SessionScene.coordinatorID), count: sessions))
  #expect(loads.withLock { $0 } == 1)
}

/// Sessions that ask while the first load runs take its failure, rather than each loading the key again.
@Test(.timeLimit(.minutes(1))) func concurrentFirstSessionsShareOneLoadThatFails() async throws {
  let scene = try await ServedScene()
  let clock = CountingClock(scene.fleet.clock)
  let loads = Mutex(0)
  let release = DispatchSemaphore(value: 0)
  let responder = responder(scene, clock: clock) { _ in
    loads.withLock { $0 += 1 }
    #expect(release.wait(timeout: .now() + releaseWaitLimit) == .success)
    throw SigningKeyFileError.io(errno: EMFILE)
  }
  let sessions = 8
  let outcomes = try await firstSessions(sessions, of: responder, reading: clock, release: release)
  #expect(outcomes == Array(repeating: .failure(keyUnusable), count: sessions))
  #expect(loads.withLock { $0 } == 1)
  #expect(failures(scene) == [["reason": "transient"]: 1])
}

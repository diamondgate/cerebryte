import CerebryteCoordinator
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteStorage

// A node catching up through heartbeat replies (docs/spec/roster.md, "Persistence and catch-up"): a real
// coordinator state directory, served by the real API, and a node's roster store on its own database. Every
// step opens both afresh, so each is also a restart of both.

/// A node's state database as a worker's will have: a replay store and a roster chain; "NODE" in the header.
private let nodeKind = DatabaseKind(
  name: "node", applicationID: 0x4E4F_4445, migrations: SQLiteReplayStore.migrations + RosterStore.migrations)

private struct Scene {
  let fleet: Fleet
  let coordinatorState: TemporaryDirectory
  let nodeState: TemporaryDirectory

  init() throws {
    fleet = try Fleet()
    coordinatorState = try TemporaryDirectory()
    nodeState = try TemporaryDirectory()
    try fleet.writeTrustFile(in: coordinatorState.path)
  }

  var now: Int64 { fleet.clock.unixSeconds }

  /// Runs `body` against the coordinator, started on its state directory and stopped after.
  func coordinator<T: Sendable>(
    _ body: @Sendable (any TestClientProtocol) async throws -> T
  ) async throws -> T {
    let opened = try await CoordinatorServer.openQueue(
      stateDirectory: coordinatorState.path, clocks: .coordinator(following: fleet.clock),
      sleeper: ManualSleepClock(), alerts: { _ in },
      metrics: .forTests()
    )
    return try await CoordinatorServer.makeApplication(
      queue: opened.queue, clockGuard: opened.clockGuard,
      alerts: alertSink(Logger(label: "test"), metrics: opened.queue.metrics)
    ).test(.router) { try await body($0) }
  }

  func publish(_ rosters: [VerifiedRoster], checkpointOf named: VerifiedRoster? = nil) async throws {
    let checkpoint = try named.map { try fleet.checkpoint(of: $0) }
    let statuses = try await coordinator { client in
      var statuses: [HTTPResponse.Status] = []
      for roster in rosters { statuses.append(try await client.put("/roster", roster.encoded).status) }
      if let checkpoint { statuses.append(try await client.put("/roster/checkpoint", checkpoint).status) }
      return statuses
    }
    #expect(statuses.allSatisfy { $0 == .ok })
  }

  /// The node's roster store, opened on its state directory and closed after.
  func node<T>(_ body: (RosterStore) throws -> T) throws -> T {
    let database = try StateDatabase.open(nodeKind, in: nodeState.path, at: now)
    return try body(RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock))
  }

  /// One heartbeat from the node, signed under the roster it holds, and what it adopts from the reply or the
  /// refusal: the rosters in order, then the checkpoint. The status, and whether the node held a roster
  /// permitting all work before the checkpoint was applied.
  @discardableResult
  func heartbeat() async throws -> (status: HTTPResponse.Status, permittedBeforeCheckpoint: Bool) {
    let held = try node { try $0.load().held }
    let heartbeat = try fleet.heartbeat(rosterVersion: held?.head.rosterVersion ?? 0)
    let (status, carried) = try await coordinator { client in
      let response = try await inSession(of: Fleet.mac) {
        try await client.post("/nodes/heartbeat", heartbeat)
      }
      return (response.status, try response.json(Carried.self))
    }
    let now = now
    return try node { store in
      let adopted = store.adopt(sequence: carried.rosters ?? [], onto: held)
      #expect(adopted.refusal == nil)
      let before = adopted.held?.staleness.permits(.other, at: now) ?? false
      if let checkpoint = carried.roster_checkpoint, let current = adopted.held {
        _ = try store.adoptCheckpoint(checkpoint, onto: current)
      }
      return (status, before)
    }
  }

  func staleness() throws -> RosterStaleness? { try node { try $0.load().held?.staleness } }
  func head() throws -> VerifiedRoster? { try node { try $0.load().held?.head } }

  /// The node's chain extended by `count` rosters after `last`.
  func successors(of last: VerifiedRoster, _ count: Int) throws -> [VerifiedRoster] {
    var rosters: [VerifiedRoster] = []
    for _ in 0..<count {
      let previous = rosters.last ?? last
      rosters.append(
        try fleet.successor(of: previous) { $0.minimumEngineVersion = "0.1.\(previous.rosterVersion + 1)" })
    }
    return rosters
  }
}

/// What a heartbeat reply or an authenticated refusal carries for the node's roster.
private struct Carried: Decodable {
  let rosters: [Data]?
  let roster_checkpoint: Data?
}

@Test(.timeLimit(.minutes(1))) func anOfflineNodeCatchesUpThroughHeartbeatReplies() async throws {
  let scene = try Scene()
  let fleet = scene.fleet

  // 1. Genesis and its checkpoint: the node starts empty, heartbeats under version 0 and takes all work.
  try await scene.publish([fleet.roster], checkpointOf: fleet.roster)
  try await scene.heartbeat()
  #expect(try scene.head()?.rosterVersion == 1)
  #expect(try scene.staleness()?.permits(.secretBearing, at: scene.now) == true)

  // 2. Versions 2 to 4 and the checkpoint of 4 arrive in one reply: the rosters alone permit nothing, since a
  // roster is not its own checkpoint.
  let middle = try scene.successors(of: fleet.roster, 3)
  try await scene.publish(middle, checkpointOf: middle[2])
  let second = try await scene.heartbeat()
  #expect(!second.permittedBeforeCheckpoint)
  #expect(try scene.head()?.rosterVersion == 4)
  #expect(try scene.staleness()?.permits(.secretBearing, at: scene.now) == true)

  // A snapshot of the coordinator at version 4, for step 8.
  let snapshot = try StateDatabase.open(
    CoordinatorDatabase.kind, in: scene.coordinatorState.path, at: scene.now
  )
  .withConnection {
    try Snapshots.take(
      of: $0, kind: CoordinatorDatabase.kind, in: scene.coordinatorState.path, label: "at-version-4",
      at: scene.now)
  }

  // 3. Offline for three days, while version 5 was published and outlived its lifetime, then version 6 and its
  // checkpoint: the node catches up on both, current again.
  let late = try scene.successors(of: middle[2], 2)
  try await scene.publish([late[0]])
  fleet.clock.advance(by: 3 * 86_400)
  try await scene.publish([late[1]], checkpointOf: late[1])
  try await scene.heartbeat()
  #expect(try scene.head()?.contentHash == late[1].contentHash)
  #expect(try scene.staleness()?.age(at: scene.now) == 0)

  // 4. No checkpoint for 16 minutes: no secret-bearing work, other work still; past 24 hours, none.
  fleet.clock.advance(by: 16 * 60)
  let sixteenMinutes = try #require(try scene.staleness())
  #expect(!sixteenMinutes.permits(.secretBearing, at: scene.now))
  #expect(sixteenMinutes.permits(.other, at: scene.now))
  fleet.clock.advance(by: 86_400 + 1 - 16 * 60)
  #expect(try scene.staleness()?.permits(.other, at: scene.now) == false)

  // 5 and 6. Both restart on every step; the chain each holds is re-verified and the node carries on at the
  // same version, with the same age.
  let age = try scene.staleness()?.age(at: scene.now)
  #expect(try await scene.heartbeat().status == .ok)
  #expect(try scene.head()?.rosterVersion == 6)
  #expect(try scene.staleness()?.age(at: scene.now) == age)

  // 8. Restoring the coordinator's version-4 snapshot keeps version 6 and its checkpoint.
  let restored = try Snapshots.restore(
    CoordinatorDatabase.kind, in: scene.coordinatorState.path, snapshot: snapshot, at: scene.now,
    trust: fleet.fleetTrust)
  #expect(restored.rosters == RosterCarry(versions: [5, 6], checkpointCarried: true, stopped: nil))
  #expect(try await scene.heartbeat().status == .ok)

  // 7. A roster suspending the node: its heartbeat is refused with the reason alone, since a suspended node may
  // read no more rosters. Once a roster reinstates it, its heartbeat catches it up on both.
  let suspending = try fleet.successor(of: late[1]) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .suspended
    }
  }
  try await scene.publish([suspending])
  #expect(try await scene.heartbeat().status == .forbidden)
  #expect(try scene.head()?.rosterVersion == 6)
  let reinstating = try fleet.successor(of: suspending) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .active
    }
  }
  try await scene.publish([reinstating])
  #expect(try await scene.heartbeat().status == .ok)
  let head = try #require(try scene.head())
  #expect(head.rosterVersion == 8)
  #expect(head.entry(for: .rosterKey(Fleet.mac))?.isActive == true)
}

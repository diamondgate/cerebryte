import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing
import Yams

@testable import CerebryteCoordinator
@testable import CerebryteQueue
@_spi(Testing) @testable import CerebryteStorage

// The coordinator judges time by its clock guard (docs/spec/time.md): what it verifies, signs and sweeps by never goes
// back, whatever its system clock does, and a restart keeps the mark.

/// The clock guard at work as the coordinator's sweep runs it, logging and counting nowhere a test looks.
func testClock(_ clockGuard: ClockGuard) -> CoordinatorClock {
  let logger = Logger(label: "test")
  let metrics = MetricRegistry.forTests()
  return CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger)
}

/// `clock_reset_refused` is logged once per reason within its window, which is measured on the monotonic clock: it
/// passes while the coordinator is behind its mark, its guarded time standing still.
@Test(.timeLimit(.minutes(1))) func theResetRefusalLogWindowPassesWhileTheCoordinatorIsBehind() throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let clockGuard = try ClockGuard(
    store: ClockMarkStore(database: try inMemoryCoordinatorDatabase()), system: fleet.clock,
    monotonic: monotonic,
    boot: NoBootClock(), markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  let logger = Logger(label: "test")
  let metrics = MetricRegistry.forTests()
  let clock = CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger,
    resetRefusalLogWindow: 30)
  fleet.clock.advance(by: -3_600)
  #expect(clockGuard.status.state == .behind)
  var admitted = [clock.resetRefusalToLog("mark_mismatch"), clock.resetRefusalToLog("mark_mismatch")]
  admitted.append(clock.resetRefusalToLog("expired"))
  monotonic.advance(by: .seconds(29))
  admitted.append(clock.resetRefusalToLog("mark_mismatch"))
  monotonic.advance(by: .seconds(1))
  admitted.append(clock.resetRefusalToLog("mark_mismatch"))
  #expect(admitted == [0, nil, 0, nil, 2])
}

/// A coordinator state directory holding the fleet's trust file and its genesis roster with a checkpoint.
private func coordinatorState(_ fleet: Fleet) throws -> TemporaryDirectory {
  let directory = try TemporaryDirectory()
  try fleet.writeTrustFile(in: directory.path)
  let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
  let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
  let held = try #require(store.adopt(fleet.roster.encoded, onto: nil).held)
  _ = try store.adoptCheckpoint(try fleet.checkpoint(of: fleet.roster), onto: held)
  return directory
}

/// Starts the coordinator on `directory`, its system clock the fleet's, once a coordinator stopped before has let go
/// of the database: a stopped server can release it after its run returns.
private func start(_ directory: TemporaryDirectory, _ fleet: Fleet) async throws -> OpenedQueue {
  var opened: OpenedQueue?
  try await eventually {
    do {
      opened = try await CoordinatorServer.openQueue(
        stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock),
        sleeper: ManualSleepClock(), alerts: { _ in }, metrics: .forTests())
      return true
    } catch CoordinatorStartupError.storage(.alreadyOpenInThisProcess) {
      return false
    }
  }
  return try #require(opened)
}

private func application(_ opened: OpenedQueue, log: CapturedLog? = nil) throws -> some ApplicationProtocol {
  let logger = log.map { log in Logger(label: "test") { _ in log } } ?? Logger(label: "test")
  return try CoordinatorServer.makeApplication(
    queue: opened.queue, clockGuard: opened.clockGuard,
    alerts: alertSink(logger, metrics: opened.queue.metrics),
    configuration: .init(port: 0), logger: logger)
}

/// A heartbeat by `node` whose last fresh second is `seconds` before `time`.
private func heartbeat(by node: String, freshUntil seconds: Int64, before time: Int64, _ fleet: Fleet) throws
  -> Data
{
  try fleet.heartbeat(by: node, issuedAt: time - seconds - SignedObjectVerifier.clockTolerance - 60)
}

/// A system clock turned back less than the backwards limit leaves the coordinator holding at its mark: an object
/// fresh by the system clock but expired by the mark is refused, one fresh at the mark accepted.
@Test(.timeLimit(.minutes(1))) func aCoordinatorWhoseClockIsTurnedBackJudgesByItsMark() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let opened = try await start(directory, fleet)
  let marked = Fleet.start + 300
  try await application(opened).testInSession { client in
    fleet.clock.advance(by: 300)
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: -4)
    let stale = try await client.post(
      "/nodes/heartbeat", try heartbeat(by: Fleet.otherMac, freshUntil: 2, before: marked, fleet))
    #expect(stale.status == .badRequest)
    #expect(stale.problem?.reason == "expired")
    let fresh = try heartbeat(by: Fleet.linux, freshUntil: 0, before: marked, fleet)
    #expect(try await client.post("/nodes/heartbeat", fresh).status == .ok)
  }
  #expect(opened.clockGuard.status == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
}

/// A heartbeat accepted once is never accepted again, even with the clock turned back past it once its replay record
/// has been pruned: behind its mark the coordinator refuses it with the rest, and once the clock is back the mark has
/// it expired.
@Test(.timeLimit(.minutes(1))) func anObjectIsNotAcceptedAgainOnceTheClockIsTurnedBackPastItsReplayRecord()
  async throws
{
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let opened = try await start(directory, fleet)
  let first = try fleet.heartbeat()
  try await application(opened).testInSession { client in
    #expect(try await client.post("/nodes/heartbeat", first).status == .ok)
    // Past the heartbeat's expiry and the tolerance it is held for; the next insert prunes its record.
    fleet.clock.advance(by: 400)
    let later = try fleet.heartbeat(by: Fleet.otherMac)
    #expect(try await client.post("/nodes/heartbeat", later).status == .ok)
    #expect(try await client.post("/nodes/heartbeat", first).problem?.reason == "expired")

    fleet.clock.advance(by: -390)
    let turnedBack = try await client.post("/nodes/heartbeat", first)
    #expect(turnedBack.status == .serviceUnavailable)
    #expect(turnedBack.problem?.reason == "clock_behind")
    fleet.clock.advance(by: 390)
    #expect(try await client.post("/nodes/heartbeat", first).problem?.reason == "expired")
  }
}

/// A restart keeps the mark: the coordinator writes it as it runs and at shutdown, so one started again with its
/// clock turned back still judges by it.
@Test(.timeLimit(.minutes(1))) func aRestartedCoordinatorKeepsItsMark() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let marked = Fleet.start + 300
  do {
    let opened = try await start(directory, fleet)
    try await application(opened).test(.live) { _ in
      fleet.clock.advance(by: 300)
      _ = try await opened.queue.heartbeat(try fleet.heartbeat())
    }
  }
  fleet.clock.advance(by: -4)
  let restarted = try await start(directory, fleet)
  #expect(restarted.clockGuard.status == ClockStatus(state: .holding, highWater: marked, behindSeconds: 4))
  try await application(restarted).testInSession { client in
    let stale = try await client.post(
      "/nodes/heartbeat", try heartbeat(by: Fleet.otherMac, freshUntil: 2, before: marked, fleet))
    #expect(stale.problem?.reason == "expired")
  }
}

/// A clock stepped back past the limit never stops the coordinator: it starts behind, loads its roster and answers
/// its health check, and its time stays at the mark.
@Test(.timeLimit(.minutes(1))) func aCoordinatorWhoseClockWasSteppedBackStillStarts() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
    fleet.clock.advance(by: 600)
    try clockGuard.flush()
  }
  fleet.clock.advance(by: -600)
  let log = CapturedLog()
  let opened = try await start(directory, fleet)
  #expect(
    opened.clockGuard.status == ClockStatus(state: .behind, highWater: Fleet.start + 600, behindSeconds: 600))
  #expect(opened.queue.heldRoster?.roster.document.version == 1)
  #expect(Int64(opened.clockGuard.clock.now().timeIntervalSince1970) == Fleet.start + 600)
  try await application(opened, log: log).test(.router) { client in
    let health = try await client.execute(uri: "/health", method: .get)
    #expect(health.status == .ok)
  }
}

/// The coordinator judges a hello by its mark but signs its session accept at what its clock reads, so the accept
/// says the coordinator's clock: with its clock turned back within the limit, a hello fresh by the clock but expired
/// at the mark is refused, and the accept to a fresh one is issued at the clock, not the mark.
@Test(.timeLimit(.minutes(1))) func theCoordinatorJudgesAHelloByItsMarkAndSignsItsAcceptByItsClock()
  async throws
{
  let coordinator = try Coordinator(published: false)
  let fleet = coordinator.fleet
  _ = try await coordinator.queue.publishRoster(fleet.roster.encoded)
  let routing = try SessionScene.routing(fleet)
  _ = try await coordinator.queue.publishRoster(routing.encoded)
  let pinning = try await coordinator.queue.pinCoordinatorIdentity(
    nodeID: SessionScene.coordinatorID, publicKey: fleet.key(SessionScene.coordinatorID).publicKey,
    requestID: UUID())
  guard case .pinned = pinning else { throw SessionSceneError.unexpected("not pinned") }
  let key = fleet.key(SessionScene.coordinatorID)
  try await coordinator.application(responderKey: { _ in key }).testInSession { client in
    fleet.clock.advance(by: 300)
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: -4)
    let initiator = try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: fleet.key(Fleet.laptop)),
      responder: SessionScene.coordinatorID, roster: routing, highestEpochSeen: routing.document.epoch,
      clock: fleet.clock)
    let accepted = try await client.post("/sessions", initiator.hello)
    #expect(accepted.status == .ok)
    #expect(try SignedObject(parsing: Data(buffer: accepted.body)).header.issuedAt == Fleet.start + 296)

    // Fresh until 298 by its expiry and the tolerance: fresh by the clock, expired at the mark.
    let stale = try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: fleet.key(Fleet.laptop)),
      responder: SessionScene.coordinatorID, roster: routing, highestEpochSeen: routing.document.epoch,
      clock: ManualClock(Fleet.start + 58))
    let refused = try await client.post("/sessions", stale.hello)
    #expect(refused.problem?.reason == "expired")
  }
}

// MARK: - Refusing work

/// One operation of the API document, routed as its path, method and body's media type say, with a value of the
/// right form for each path parameter.
private struct RoutedOperation {
  let id: String
  let method: HTTPRequest.Method
  let uri: String
  let mediaType: String?
}

private func routedOperations() throws -> [RoutedOperation] {
  let specURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
  let spec = try #require(try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
  let paths = try #require(spec["paths"] as? [String: [String: Any]])
  let components = try #require(spec["components"] as? [String: Any])
  let bodies = try #require(components["requestBodies"] as? [String: [String: Any]])
  let values = [
    "{jobId}": String(repeating: "a", count: 64), "{attempt}": "1",
    "{tokenId}": UUID().uuidString.lowercased(), "{requestId}": UUID().uuidString.lowercased(),
    "{nodeId}": Fleet.mac,
  ]
  var routed: [RoutedOperation] = []
  for (path, operations) in paths {
    let uri = values.reduce(path) { $0.replacingOccurrences(of: $1.key, with: $1.value) }
    for (method, operation) in operations {
      guard let operation = operation as? [String: Any], let id = operation["operationId"] as? String else {
        continue
      }
      var body = operation["requestBody"] as? [String: Any]
      if let reference = body?["$ref"] as? String {
        body = bodies[String(reference.split(separator: "/").last ?? "")]
      }
      let mediaType = (body?["content"] as? [String: Any])?.keys.first
      routed.append(
        RoutedOperation(
          id: id, method: HTTPRequest.Method(rawValue: method.uppercased()) ?? .get, uri: uri,
          mediaType: mediaType))
    }
  }
  return routed.sorted { $0.id < $1.id }
}

/// A coordinator whose clock refuses work, `behind` its mark or `unconfirmed`.
private func refusing(_ state: ClockState) throws -> Coordinator {
  guard state == .behind else { return try Coordinator(clockAheadOfMark: 600) }
  let coordinator = try Coordinator()
  coordinator.fleet.clock.advance(by: 600)
  _ = coordinator.clockGuard.status
  coordinator.fleet.clock.advance(by: -600)
  return coordinator
}

/// While the clock refuses new work, every operation but the health check answers 503 with the state's reason and
/// `Retry-After`, before anything about the request is checked; the health check answers as ever. Each is sent as
/// inside a session, which a signed request needs before the clock is looked at. Publishing a clock
/// reset is gated in its handler instead, which answers the same for a reset of any node but the coordinator, as
/// here, and takes one of its own (ClockResetTests).
@Test(.timeLimit(.minutes(1)), arguments: [ClockState.behind, .unconfirmed])
func whileTheClockRefusesWorkEveryOperationButHealthIsUnavailable(state: ClockState) async throws {
  let coordinator = try refusing(state)
  #expect(coordinator.clockGuard.status.state == state)
  let operations = try routedOperations()
  #expect(operations.count == 31)
  let key = coordinator.fleet.key(SessionScene.coordinatorID)
  try await coordinator.application(responderKey: { _ in key }).testInSession { client in
    for operation in operations {
      let response = try await client.execute(
        uri: operation.uri, method: operation.method,
        headers: operation.mediaType.map { [.contentType: $0] } ?? [:],
        body: operation.mediaType.map { _ in ByteBuffer(string: "x") })
      guard operation.id != "getHealth" else {
        #expect(response.status == .ok)
        continue
      }
      #expect(response.status == .serviceUnavailable, "\(operation.id)")
      #expect(response.problem?.reason == state.refusalReason, "\(operation.id)")
      #expect(response.headers[.retryAfter] == "5", "\(operation.id)")
    }
  }
  // A metrics read the clock refused is counted as refused for the clock only, not as a read refused.
  let metrics = coordinator.queue.metrics
  #expect(metrics.series(MetricCatalog.metricsReadsTotal).isEmpty)
  #expect(metrics.value(MetricCatalog.clockWorkRefusedTotal, ["operation": "getMetrics"]) == 1)
}

/// Outside a session, while the clock refuses new work, every operation that must travel in a session, a read or a
/// signed request, is still refused `session_required` from its operation, ahead of the clock: what it may never be
/// answered outside a session does not depend on the clock. Only the others answer for the clock.
@Test(.timeLimit(.minutes(1)))
func whileTheClockRefusesWorkAnOperationOnlyASessionCarriesIsRefusedForItsSessionOutsideOne() async throws {
  let coordinator = try refusing(.behind)
  let operations = try routedOperations()
  let required = Set(RecordedHandlers.routes.values.filter { $0.use == .required }.map(\.operation))
  #expect(required.isSuperset(of: ["listJobs", "getJob", "getMetrics", "reportHeartbeat", "claimJob"]))
  try await coordinator.application().test(.router) { client in
    for operation in operations where operation.id != "getHealth" {
      let response = try await client.execute(
        uri: operation.uri, method: operation.method,
        headers: operation.mediaType.map { [.contentType: $0] } ?? [:],
        body: operation.mediaType.map { _ in ByteBuffer(string: "x") })
      if required.contains(operation.id) {
        #expect(response.status == .unauthorized, "\(operation.id)")
        #expect(response.problem?.reason == "session_required", "\(operation.id)")
      } else {
        #expect(response.status == .serviceUnavailable, "\(operation.id)")
        #expect(response.problem?.reason == ClockState.behind.refusalReason, "\(operation.id)")
      }
    }
  }
  let metrics = coordinator.queue.metrics
  let refusedForTheClock = Set(
    metrics.series(MetricCatalog.clockWorkRefusedTotal).keys.compactMap { $0["operation"] })
  #expect(refusedForTheClock.isDisjoint(with: required))
  // The hello the clock refused never reached the session table: it is counted refused all the same.
  #expect(refusedForTheClock.contains("openSession"))
  #expect(metrics.series(MetricCatalog.handshakesTotal) == [["result": "refused"]: 1])
  #expect(metrics.value(MetricCatalog.sessionRequiredTotal, ["operation": "listJobs"]) == 1)
  #expect(metrics.series(MetricCatalog.metricsReadsTotal).isEmpty)
}

/// A coordinator behind its mark takes work again by itself once its clock is back.
@Test(.timeLimit(.minutes(1))) func aCoordinatorBehindItsMarkAnswersAgainOnceItsClockIsBack() async throws {
  let coordinator = try refusing(.behind)
  let fleet = coordinator.fleet
  try await coordinator.application().testInSession { client in
    let refused = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(refused.problem?.reason == "clock_behind")
    fleet.clock.advance(by: 600)
    let answered = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(answered.status == .ok)
  }
  #expect(coordinator.clockGuard.status.state == .ok)
}

/// While the clock refuses new work, the sweep lapses no offer, though guarded time has run past its timeout on the
/// old timeline. Once the step settles, the offer's timeout is pushed out by the time refused, and lapses only then.
@Test(.timeLimit(.minutes(1))) func theSweepChangesNothingWhileTheClockRefusesWork() async throws {
  let fleet = try Fleet()
  let database = try inMemoryCoordinatorDatabase()
  let job: JobRecord
  do {
    // The queue as the last run left it: an offer standing, its mark seeded at the database's making.
    let queue = JobQueue(
      database: database, roster: fleet.rosterHolder(), clock: fleet.clock, sleeper: ManualSleepClock(),
      metrics: .forTests())
    guard case .created(let created) = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    job = created
    _ = try await queue.heartbeat(try fleet.heartbeat())
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    guard case .offer = try await queue.claim(try fleet.claim()) else {
      throw CoordinatorTestError.unexpected
    }
  }
  fleet.clock.advance(by: 600)
  let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
  #expect(clockGuard.status.state == .unconfirmed)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: clockGuard.clock, sleeper: ManualSleepClock(),
    metrics: .forTests(), clockRefusals: { clockGuard.refusals })
  let sleeper = ManualSleepClock()
  let service = Task {
    await SweepService(
      queue: queue, sessions: nil,
      clock: testClock(clockGuard),
      sleeper: sleeper, logger: Logger(label: "test")
    ).run()
  }
  defer { service.cancel() }
  let interval = Duration.seconds(queue.policy.sweepInterval)
  try await eventually { sleeper.sleeperCount == 1 }
  fleet.clock.advance(by: 100)
  #expect(Int64(clockGuard.clock.now().timeIntervalSince1970) == Fleet.start + 100)
  sleeper.advance(by: interval)
  try await eventually { sleeper.sleeperCount == 1 }
  #expect(try await queue.job(job.jobID, for: Fleet.laptop).state != .queued)

  fleet.clock.advance(by: 30)
  #expect(clockGuard.status.state == .ok)
  #expect(clockGuard.refusals.refusedSeconds == 730)
  sleeper.advance(by: interval)
  try await eventually { sleeper.sleeperCount == 1 }
  #expect(try await queue.job(job.jobID, for: Fleet.laptop).state == .assigned)

  fleet.clock.advance(by: 61)
  sleeper.advance(by: interval)
  try await eventually { try await queue.job(job.jobID, for: Fleet.laptop).state == .queued }
}

// MARK: - Forward steps

/// No boot clock: a start cannot tell time that passed from a step.
private struct NoBootClock: BootClock {
  func now() -> BootReading? { nil }
}

/// A coordinator's system clock stepped forward is not adopted before it settles: it stays on its old timeline and
/// answers 503 `clock_unconfirmed`, so a request signed at the new time is neither judged nor recorded. Once the step
/// has held for `clock_step_settle_seconds`, the new time is adopted and the request is answered.
@Test(.timeLimit(.minutes(1))) func aCoordinatorAdoptsAForwardStepOnlyOnceItSettles() async throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let database = try inMemoryCoordinatorDatabase()
  let clockGuard = try NodeClocks(system: fleet.clock) { store in
    try ClockGuard(
      store: store, system: fleet.clock, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  }.clockGuard(on: database)
  let queue = JobQueue(
    database: database, roster: fleet.rosterHolder(), clock: clockGuard.clock, sleeper: ManualSleepClock(),
    metrics: .forTests())
  let application = try CoordinatorServer.makeApplication(
    queue: queue, clockGuard: clockGuard, alerts: alertSink(Logger(label: "test"), metrics: queue.metrics),
    configuration: .init(port: 0))
  let settle = ClockGuardSettings.defaults.stepSettleSeconds
  try await application.testInSession { client in
    #expect(try await client.post("/nodes/heartbeat", try fleet.heartbeat()).status == .ok)
    fleet.clock.advance(by: 3_600)
    let stepped = try await client.post("/nodes/heartbeat", try fleet.heartbeat(by: Fleet.otherMac))
    #expect(stepped.problem?.reason == "clock_unconfirmed")
    #expect(Int64(clockGuard.clock.now().timeIntervalSince1970) == Fleet.start)
    fleet.clock.advance(by: TimeInterval(settle - 1))
    monotonic.advance(by: .seconds(settle - 1))
    let settling = try await client.post("/nodes/heartbeat", try fleet.heartbeat(by: Fleet.otherMac))
    #expect(settling.problem?.reason == "clock_unconfirmed")
    fleet.clock.advance(by: 1)
    monotonic.advance(by: .seconds(1))
    let settled = try await client.post("/nodes/heartbeat", try fleet.heartbeat(by: Fleet.otherMac))
    #expect(settled.status == .ok)
  }
  #expect(clockGuard.status == ClockStatus(state: .ok, highWater: fleet.clock.unixSeconds, behindSeconds: 0))
}

// MARK: - After a refusal

/// A coordinator started on `directory` as `serve` starts it, its system clock the fleet's and its monotonic clock
/// its own, with no boot clock.
private struct SteppedCoordinator {
  let clockGuard: ClockGuard
  let queue: JobQueue
  let system: ManualClock
  let monotonic = ManualSleepClock()

  init(_ directory: TemporaryDirectory, _ fleet: Fleet) async throws {
    let system = fleet.clock
    let monotonic = self.monotonic
    let clocks = NodeClocks(system: system) { store in
      try ClockGuard(
        store: store, system: system, monotonic: monotonic, boot: NoBootClock(),
        markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
    }
    let opened = try await CoordinatorServer.openQueue(
      stateDirectory: directory.path, clocks: clocks, sleeper: ManualSleepClock(), alerts: { _ in },
      metrics: .forTests())
    self.system = system
    clockGuard = opened.clockGuard
    queue = opened.queue
  }

  /// Time passes, on the system clock and the monotonic clock alike, and the coordinator reads its clock.
  func pass(_ seconds: Int64) {
    system.advance(by: TimeInterval(seconds))
    monotonic.advance(by: .seconds(seconds))
    _ = clockGuard.status
  }

  /// Settles a forward step: the guard takes work again.
  func settle() {
    pass(ClockGuardSettings.defaults.stepSettleSeconds)
  }
}

/// A job submitted by the laptop, offered to `node` and, unless `started` is false, started there. Answers its
/// offer.
private func offeredJob(
  on queue: JobQueue, to node: String = Fleet.mac, schedule: Schedule = Fleet.defaultSchedule,
  started: Bool = true, _ fleet: Fleet
) async throws -> Offer {
  guard case .created = try await queue.submit(try fleet.jobSpec(schedule: schedule)) else {
    throw CoordinatorTestError.notCreated
  }
  _ = try await queue.heartbeat(try fleet.heartbeat(by: node))
  await queue.completeClockExchange(of: node, agreeingWith: fleet.clock)
  guard case .offer(let offer) = try await queue.claim(try fleet.claim(by: node)) else {
    throw CoordinatorTestError.unexpected
  }
  if started {
    _ = try await queue.start(
      try fleet.start(offer.jobID, attempt: offer.attempt, by: node), jobID: offer.jobID,
      attempt: offer.attempt)
  }
  return offer
}

/// A coordinator restarted after `downtime`, unable to tell it from a step, refuses heartbeats until it settles. Once
/// it takes work again its nodes have a full window to heartbeat before they are suspect, so the job running on one
/// carries on; silence from then counts as usual.
@Test(.timeLimit(.minutes(1)), arguments: [30, 90, 600] as [Int64])
func aCoordinatorRestartedUnconfirmedTakesNoNodeForLost(downtime: Int64) async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let running: Offer
  do {
    let before = try await SteppedCoordinator(directory, fleet)
    running = try await offeredJob(on: before.queue, fleet)
    try before.clockGuard.flush()
  }
  fleet.clock.advance(by: TimeInterval(downtime))
  let coordinator = try await SteppedCoordinator(directory, fleet)
  #expect(coordinator.clockGuard.status.state == .unconfirmed)
  coordinator.settle()
  #expect(coordinator.clockGuard.status.state == .ok)
  try await coordinator.queue.sweep()
  #expect(try await coordinator.queue.job(running.jobID, for: Fleet.laptop).state == .running)
  coordinator.pass(QueuePolicy().nodeLostAfter)
  try await coordinator.queue.sweep()
  #expect(try await coordinator.queue.job(running.jobID, for: Fleet.laptop).state == .running)
  coordinator.pass(1)
  try await coordinator.queue.sweep()
  #expect(try await coordinator.queue.job(running.jobID, for: Fleet.laptop).stateReason == .nodeLost)
}

/// A forward step while a job runs on one node and another node holds an offer: the coordinator refuses their
/// heartbeats and the offer's start while it settles. Once it takes work again neither node is suspect, the job is
/// still running, and the offer, pushed out by the time refused, can still be started.
@Test(.timeLimit(.minutes(1)), arguments: [10, 61, 600] as [Int64])
func aForwardStepTakesNoNodeForSuspectAndLapsesNoOffer(step: Int64) async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let coordinator = try await SteppedCoordinator(directory, fleet)
  let running = try await offeredJob(on: coordinator.queue, fleet)
  let offered = try await offeredJob(on: coordinator.queue, to: Fleet.otherMac, started: false, fleet)
  fleet.clock.advance(by: TimeInterval(step))
  #expect(coordinator.clockGuard.status.state == .unconfirmed)
  try await coordinator.queue.sweep()
  coordinator.settle()
  try await coordinator.queue.sweep()
  #expect(try await coordinator.queue.job(running.jobID, for: Fleet.laptop).state == .running)
  #expect(try await coordinator.queue.job(offered.jobID, for: Fleet.laptop).state == .assigned)
  let started = try await coordinator.queue.start(
    try fleet.start(offered.jobID, attempt: offered.attempt, by: Fleet.otherMac), jobID: offered.jobID,
    attempt: offered.attempt)
  #expect(started.state == .running)
}

/// The first request after a refusal that judges an offer's timeout.
enum FirstAfterRefusal: CaseIterable, Sendable {
  case sweep, start, heartbeat, cancel
}

/// Whichever request judges an offer's timeout first once the clock takes work again, it finds the offer standing,
/// its timeout pushed out by the time refused: the sweep lapses nothing, a start is taken, a heartbeat listing the
/// offer starts it, and a cancel of a side-effects job ends the offer at once rather than holding it as lapsed.
@Test(.timeLimit(.minutes(1)), arguments: FirstAfterRefusal.allCases)
func theFirstRequestAfterARefusalFindsTheOfferStanding(first: FirstAfterRefusal) async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let coordinator = try await SteppedCoordinator(directory, fleet)
  var schedule = Fleet.defaultSchedule
  if first == .cancel { schedule.retrySafety = .sideEffects }
  let offer = try await offeredJob(on: coordinator.queue, schedule: schedule, started: false, fleet)
  let queue = coordinator.queue
  fleet.clock.advance(by: 600)
  #expect(coordinator.clockGuard.status.state == .unconfirmed)
  coordinator.settle()
  switch first {
  case .sweep:
    try await queue.sweep()
    #expect(try await queue.job(offer.jobID, for: Fleet.laptop).state == .assigned)
  case .start:
    let started = try await queue.start(
      try fleet.start(offer.jobID, attempt: offer.attempt), jobID: offer.jobID, attempt: offer.attempt)
    #expect(started.state == .running)
  case .heartbeat:
    let reply = try await queue.heartbeat(
      try fleet.heartbeat(running: [AttemptReference(jobID: offer.jobID, attempt: offer.attempt)]))
    #expect(reply.attempts.map(\.status) == [.started])
  case .cancel:
    let canceled = try await queue.cancel(try fleet.cancel(offer.jobID), jobID: offer.jobID)
    #expect(canceled.state == .canceled)
  }
}

/// How the claim that gets an offer made after a refusal ends comes in.
enum ClaimAfterRefusal: CaseIterable, Sendable {
  /// The first request after the refusal, for a job queued since before it.
  case firstRequest
  /// Waiting since before the refusal, and offered a job submitted after it.
  case waitingThroughTheRefusal
}

/// An offer made after a refusal ends never lived through it, so its timeout is not pushed out by it: it lapses
/// at the offer timeout, however the claim that got it came in.
@Test(.timeLimit(.minutes(1)), arguments: ClaimAfterRefusal.allCases)
func anOfferMadeAfterARefusalEndsLapsesOnTime(claim: ClaimAfterRefusal) async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let coordinator = try await SteppedCoordinator(directory, fleet)
  let queue = coordinator.queue
  _ = try await queue.heartbeat(try fleet.heartbeat())
  await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
  let submit = { () async throws -> Void in
    guard case .created = try await queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
  }
  let waiting: Task<ClaimOutcome, any Error>?
  switch claim {
  case .firstRequest:
    try await submit()
    waiting = nil
  case .waitingThroughTheRefusal:
    waiting = Task { try await queue.claim(try fleet.claim(waitSeconds: 25)) }
    try await eventually { await queue.waitingClaims == 1 }
  }
  fleet.clock.advance(by: 600)
  #expect(coordinator.clockGuard.status.state == .unconfirmed)
  coordinator.settle()
  #expect(coordinator.clockGuard.refusals.refusedSeconds == 720)
  let answer: ClaimOutcome
  if let waiting {
    try await submit()
    answer = try await waiting.value
  } else {
    answer = try await queue.claim(try fleet.claim())
  }
  guard case .offer(let offer) = answer else { throw CoordinatorTestError.unexpected }
  #expect(offer.offerExpiresAt == fleet.clock.unixSeconds + QueuePolicy().offerTimeout)
  coordinator.pass(30)
  _ = try await queue.heartbeat(try fleet.heartbeat())
  coordinator.pass(31)
  try await queue.sweep()
  let job = try await queue.job(offer.jobID, for: Fleet.laptop)
  #expect(job.state == .queued)
  #expect(job.attempts.last?.endReason == .offerTimedOut)
}

/// The runtime deadline of a job running through a forward step is pushed out by the guarded time the coordinator
/// spent refusing work, and stays pushed out across a restart.
@Test(.timeLimit(.minutes(1))) func aRunningJobIsNotOverdueForTimeTheCoordinatorRefusedWork() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let step: Int64 = 3_600
  let settle = ClockGuardSettings.defaults.stepSettleSeconds
  let deadline =
    Fleet.start + Fleet.defaultSchedule.maxRuntimeSeconds + QueuePolicy().runtimeGrace + step + settle
  let attempt: AttemptReference
  do {
    let coordinator = try await SteppedCoordinator(directory, fleet)
    let running = try await offeredJob(on: coordinator.queue, fleet)
    attempt = AttemptReference(jobID: running.jobID, attempt: running.attempt)
    coordinator.pass(10)
    fleet.clock.advance(by: TimeInterval(step))
    #expect(coordinator.clockGuard.status.state == .unconfirmed)
    coordinator.settle()
    #expect(coordinator.clockGuard.refusals.refusedSeconds == step + settle)
    // Heartbeats keep the node alive until the deadline.
    while wholeSeconds(coordinator.clockGuard.clock.now()) < deadline {
      _ = try await coordinator.queue.heartbeat(try fleet.heartbeat(running: [attempt]))
      try await coordinator.queue.sweep()
      #expect(try await coordinator.queue.job(attempt.jobID, for: Fleet.laptop).state == .running)
      coordinator.pass(min(30, deadline - wholeSeconds(coordinator.clockGuard.clock.now())))
    }
    try coordinator.clockGuard.flush()
  }
  let restarted = try await start(directory, fleet).queue
  _ = try await restarted.heartbeat(try fleet.heartbeat(running: [attempt]))
  try await restarted.sweep()
  #expect(try await restarted.job(attempt.jobID, for: Fleet.laptop).state == .running)
  fleet.clock.advance(by: 1)
  try await restarted.sweep()
  #expect(
    try await restarted.job(attempt.jobID, for: Fleet.laptop).attempts.last?.endReason == .runtimeExceeded)
}

/// A worker's report goes stale, and its age keeps growing, while the coordinator's clock is behind its mark: both
/// are measured on the monotonic clock, not by guarded time, which stands at the mark meanwhile.
@Test(.timeLimit(.minutes(1))) func aReportGoesStaleWhileTheCoordinatorIsBehind() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let coordinator = try await SteppedCoordinator(directory, fleet)
  let queue = coordinator.queue
  try await queue.reportNodeMetrics(
    try fleet.nodeMetrics(samples: [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)])
  )
  fleet.clock.advance(by: -3_600)
  coordinator.pass(3_000)
  #expect(coordinator.clockGuard.status.state == .behind)
  try await queue.sweep()
  let age = { queue.metrics.value(MetricCatalog.nodeMetricsReportAgeSeconds, ["node": Fleet.mac]) }
  #expect(age() == 3_000)
  let scraped = queue.scrapeSnapshot(collectedAt: 0)
  #expect(scraped.nodes?.first?.stale == true)
  #expect(!PrometheusTextEncoder.encode(scraped).contains("worker_attempts_running"))
  coordinator.pass(60)
  try await queue.sweep()
  #expect(age() == 3_060)
}

// MARK: - Logs, alerts and metrics

/// A coordinator started with its clock behind its mark logs the gap, raises `clock_behind` through the alert sink
/// once, exports its state and counts each request it refuses by operation.
@Test(.timeLimit(.minutes(1))) func aCoordinatorStartedBehindRaisesClockBehindOnceAndExportsIt() async throws
{
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  do {
    let database = try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start)
    let clockGuard = try NodeClocks.coordinator(following: fleet.clock).clockGuard(on: database)
    fleet.clock.advance(by: 600)
    try clockGuard.flush()
  }
  fleet.clock.advance(by: -600)
  let log = CapturedLog()
  let opened = try await start(directory, fleet)
  try await application(opened, log: log).testInSession { client in
    let first = try fleet.heartbeat()
    #expect(try await client.post("/nodes/heartbeat", first).status == .serviceUnavailable)
    let second = try fleet.heartbeat(by: Fleet.otherMac)
    #expect(try await client.post("/nodes/heartbeat", second).status == .serviceUnavailable)
  }
  let raised = log.all.filter { $0.1 == "clock_behind" }
  #expect(raised.count == 1)
  #expect(raised.first?.0 == .warning)
  #expect(raised.first?.2["alert"] == "true")
  #expect(raised.first?.2["behind_seconds"] == "600")
  #expect(raised.first?.2["high_water"] == "\(Fleet.start + 600)")
  let gap = log.all.first { $0.1 == "clock_gap_at_start" }
  #expect(gap?.2["gap_seconds"] == "-600")
  #expect(gap?.2["state"] == "behind")

  let metrics = opened.queue.metrics
  #expect(metrics.value(MetricCatalog.alertsTotal, ["alert": "clock_behind"]) == 1)
  #expect(
    metrics.series(MetricCatalog.clockState) == [
      ["state": "ok"]: 0, ["state": "holding"]: 0, ["state": "behind"]: 1, ["state": "unconfirmed"]: 0,
      ["state": "quarantined"]: 0,
    ])
  #expect(metrics.value(MetricCatalog.clockHighWaterTimestampSeconds) == Double(Fleet.start + 600))
  #expect(metrics.value(MetricCatalog.clockBehindSeconds) == 600)
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "started"]) == 1)
  #expect(metrics.value(MetricCatalog.clockWorkRefusedTotal, ["operation": "reportHeartbeat"]) == 2)
}

/// A forward step seen while the coordinator runs is logged and raises `clock_stepped_forward` at the next
/// checkpoint, with the step and the settle it waits for; adopting it, once settled, is logged `clock_step_adopted`, with
/// how far the mark jumped, then back to `ok`, and each is counted.
@Test(.timeLimit(.minutes(1))) func aForwardStepRaisesClockSteppedForwardAtTheNextCheckpoint() throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let clockGuard = try NodeClocks(system: fleet.clock) { store in
    try ClockGuard(
      store: store, system: fleet.clock, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  }.clockGuard(on: try inMemoryCoordinatorDatabase())
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry.forTests()
  let clock = CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger)
  clock.checkpoint()
  fleet.clock.advance(by: 3_600)
  #expect(clockGuard.status.state == .unconfirmed)
  clock.checkpoint()
  let raised = log.all.filter { $0.1 == "clock_stepped_forward" }
  #expect(raised.map { $0.2["alert"] } == [nil, "true"])
  #expect(raised.last?.2["step_seconds"] == "3600")
  #expect(raised.last?.2["settle_seconds"] == "120")
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "stepped_forward"]) == 1)
  #expect(metrics.value(MetricCatalog.clockState, ["state": "unconfirmed"]) == 1)

  fleet.clock.advance(by: 120)
  monotonic.advance(by: .seconds(120))
  clock.flush()
  let adopted = log.all.last { $0.1 == "clock_state_changed" }
  #expect(adopted?.0 == .info)
  #expect(adopted?.2["to"] == "ok")
  #expect(metrics.value(MetricCatalog.clockState, ["state": "ok"]) == 1)
  let adoption = log.all.filter { $0.1 == "clock_step_adopted" }
  #expect(adoption.map(\.0) == [.info])
  #expect(adoption.first?.2["step_seconds"] == "3720")
  #expect(adoption.first?.2["high_water"] == "\(clockGuard.status.highWater)")
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "step_adopted"]) == 1)
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 2)
}

/// A test that moves a following clock forward while the sweep reads it, between the guard's reads of the system and
/// the monotonic clock, as #219's tests could, is time passing: the coordinator stays `ok` and logs no step.
@Test(.timeLimit(.minutes(1))) func aFollowingClockMovedWhileTheSweepReadsItIsNoStep() throws {
  let fleet = try Fleet()
  let reads = StallingClock(fleet.clock) { fleet.clock.advance(by: $0) }
  let clockGuard = try NodeClocks.following(reads, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
    .clockGuard(on: try inMemoryCoordinatorDatabase())
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry.forTests()
  let clock = CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger)
  clock.checkpoint()
  reads.stall([.zero, .seconds(300)], .afterReading)
  clock.checkpoint()
  #expect(reads.armedReads == 0)
  #expect(clockGuard.status == ClockStatus(state: .ok, highWater: Fleet.start + 300, behindSeconds: 0))
  #expect(!log.all.contains { $0.1 == "clock_stepped_forward" || $0.1 == "clock_read_exhausted" })
  #expect(metrics.value(MetricCatalog.clockReadRetriesTotal) == 1)
  #expect(metrics.value(MetricCatalog.clockState, ["state": "ok"]) == 1)
}

/// A coordinator whose readings run out of tries and recover again and again writes every state change, but logs
/// each kind of change those readings cause once a minute, by its monotonic clock, with how many were left out.
@Test(.timeLimit(.minutes(1))) func aCoordinatorFlappingOnExhaustedReadingsLogsItsStateChangesOncePerWindow()
  throws
{
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let reads = StallingClock(fleet.clock) { stall in
    fleet.clock.advance(by: stall)
    monotonic.advance(by: stall)
  }
  let clockGuard = try NodeClocks(system: reads) { store in
    try ClockGuard(
      store: store, system: reads, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  }.clockGuard(on: try inMemoryCoordinatorDatabase())
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry.forTests()
  let clock = CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger)
  clock.checkpoint()
  func flap(_ times: Int) {
    for _ in 0..<times {
      reads.stall(Array(repeating: .milliseconds(20), count: ClockGuard.readTries), .afterReading)
      _ = clockGuard.clock.now()
      _ = clockGuard.clock.now()
    }
  }
  func changes() -> [[Logger.MetadataValue?]] {
    log.all.filter { $0.1 == "clock_state_changed" }.map { [$0.2["from"], $0.2["to"], $0.2["suppressed"]] }
  }
  flap(3)
  clock.checkpoint()
  #expect(changes() == [["ok", "unconfirmed", "0"], ["unconfirmed", "ok", "0"]])
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 6)
  monotonic.advance(by: .seconds(60))
  fleet.clock.advance(by: 60)
  flap(1)
  clock.checkpoint()
  #expect(changes().suffix(2) == [["ok", "unconfirmed", "2"], ["unconfirmed", "ok", "2"]])
  #expect(metrics.value(MetricCatalog.clockEventsTotal, ["event": "state_changed"]) == 8)
}

/// Readings whose every sample stalls past the spread limit are logged in one `clock_read_exhausted` at the next
/// checkpoint, two of them as `readings` 2 with the widest spread of the samples they used, and each is counted, with
/// the samples taken again. They leave the coordinator `unconfirmed` until the checkpoint's own reading, within the
/// limit, which finds the stalls were time passing, not a step.
@Test(.timeLimit(.minutes(1))) func aReadingThatRunsOutOfTriesIsLoggedAndCountedAtTheNextCheckpoint() throws {
  let fleet = try Fleet()
  let monotonic = ManualSleepClock()
  let reads = StallingClock(fleet.clock) { stall in
    fleet.clock.advance(by: stall)
    monotonic.advance(by: stall)
  }
  let clockGuard = try NodeClocks(system: reads) { store in
    try ClockGuard(
      store: store, system: reads, monotonic: monotonic, boot: NoBootClock(),
      markWriteInterval: ClockGuard.coordinatorMarkWriteInterval)
  }.clockGuard(on: try inMemoryCoordinatorDatabase())
  let log = CapturedLog()
  let logger = Logger(label: "test") { _ in log }
  let metrics = MetricRegistry.forTests()
  let clock = CoordinatorClock(
    clockGuard: clockGuard, alerts: alertSink(logger, metrics: metrics), metrics: metrics, logger: logger)
  clock.checkpoint()
  reads.stall([.seconds(40), .seconds(20), .seconds(30), .seconds(50)], .afterReading)
  _ = clockGuard.clock.now()
  // A second reading that runs out of tries before the write: its tightest sample is 25 s apart.
  reads.stall([.seconds(25), .seconds(35), .seconds(45), .seconds(55)], .afterReading)
  _ = clockGuard.clock.now()
  #expect(log.all.filter { $0.1 == "clock_read_exhausted" }.isEmpty)
  clock.checkpoint()
  let exhausted = log.all.filter { $0.1 == "clock_read_exhausted" }
  #expect(exhausted.map(\.0) == [.warning])
  #expect(
    exhausted.first?.2 == [
      "readings": "2", "max_spread_milliseconds": "25000", "limit_milliseconds": "10", "tries": "4",
    ])
  #expect(
    log.all.filter { $0.1 == "clock_state_changed" }.map { [$0.2["from"], $0.2["to"]] } == [
      ["ok", "unconfirmed"], ["unconfirmed", "ok"],
    ])
  #expect(!log.all.contains { $0.1 == "clock_stepped_forward" })
  #expect(metrics.value(MetricCatalog.clockReadRetriesTotal) == 6)
  #expect(metrics.value(MetricCatalog.clockReadExhaustedTotal) == 2)
  #expect(metrics.value(MetricCatalog.clockState, ["state": "ok"]) == 1)
  clock.checkpoint()
  #expect(log.all.filter { $0.1 == "clock_read_exhausted" }.count == 1)
  #expect(metrics.value(MetricCatalog.clockReadExhaustedTotal) == 2)
}

/// A clock setting other than its default is logged at start, as every coordinator setting is.
@Test(.timeLimit(.minutes(1))) func aClockSettingOtherThanItsDefaultIsLoggedAtStart() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  var settings = ClockGuardSettings()
  settings.stepSettleSeconds = 600
  let log = CapturedLog()
  _ = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path,
    clocks: .following(
      fleet.clock, settings: settings, markWriteInterval: ClockGuard.coordinatorMarkWriteInterval),
    sleeper: ManualSleepClock(), alerts: { _ in }, metrics: .forTests(),
    logger: Logger(label: "test") { _ in log })
  let changed = log.all.filter { $0.1 == "coordinator_setting_changed" }.map(\.2)
  #expect(changed == [["setting": "clock_step_settle_seconds", "value": "600", "default": "120"]])
}

/// A clock refusal threshold other than its default reaches the queue and is logged at start.
@Test(.timeLimit(.minutes(1))) func aClockRefusalThresholdOtherThanItsDefaultIsLoggedAtStart() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let log = CapturedLog()
  let opened = try await CoordinatorServer.openQueue(
    stateDirectory: directory.path, clocks: .coordinator(following: fleet.clock), sleeper: ManualSleepClock(),
    alerts: { _ in }, metrics: .forTests(), logger: Logger(label: "test") { _ in log },
    clockRefusalsExclusionThreshold: 5)
  #expect(opened.queue.clockRefusalsExclusionThreshold == 5)
  let changed = log.all.filter { $0.1 == "coordinator_setting_changed" }.map(\.2)
  #expect(changed == [["setting": "clock_refusals_exclusion_threshold", "value": "5", "default": "3"]])
}

/// The clock's labels are the guard's states and event kinds, each exported under its own name.
@Test(.timeLimit(.minutes(1))) func theClockLabelsAreTheGuardsStatesAndEvents() {
  #expect(ClockStateLabel.allCases.count == ClockState.allCases.count)
  for state in ClockState.allCases { #expect(ClockStateLabel(state).rawValue == state.rawValue) }
  #expect(ClockEventLabel.allCases.count == ClockEvent.Kind.allCases.count)
  for kind in ClockEvent.Kind.allCases { #expect(ClockEventLabel(kind).rawValue == kind.rawValue) }
}

/// A coordinator whose clock ran an hour ahead, doing `whileAhead` there, its mark set back by a reset naming it, the
/// quarantine carried out.
private func resetAfterAnHourAhead(
  _ opened: OpenedQueue, _ fleet: Fleet, whileAhead: () async throws -> Void = {}
) async throws {
  let clock = testClock(opened.clockGuard)
  clock.checkpoint()
  fleet.clock.advance(by: 3_600)
  _ = opened.clockGuard.status
  try await whileAhead()
  fleet.clock.advance(by: -3_600)
  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: opened.clockGuard.clock
  ).verify(
    try fleet.clockReset(for: Fleet.otherMac, replaces: Fleet.start + 3_600), current: fleet.roster,
    highestEpochSeen: 1)
  try clock.apply(ClockReset(verified), as: Fleet.otherMac)
  await clock.carryOutQuarantine(queue: opened.queue, sessions: nil)
  #expect(opened.clockGuard.status.state == .ok)
}

/// A snapshot of the coordinator's database in `directory`, named for `label`.
private func snapshot(_ directory: TemporaryDirectory, _ label: String) throws -> String {
  try StateDatabase.open(CoordinatorDatabase.kind, in: directory.path, at: Fleet.start).withConnection {
    try Snapshots.take(
      of: $0, kind: CoordinatorDatabase.kind, in: directory.path, label: label, at: Fleet.start)
  }
}

/// Restores `snapshot`, saving the database it replaces as a snapshot named for `at`.
private func restore(_ snapshot: String, in directory: TemporaryDirectory, _ fleet: Fleet, at: Int64) throws {
  _ = try Snapshots.restore(
    CoordinatorDatabase.kind, in: directory.path, snapshot: snapshot, at: at, trust: fleet.fleetTrust)
}

/// The coordinator takes no claim or heartbeat from a node signed no later than the latest it took from that node
/// before its reset, and takes one signed later. So it stays after a restart, and after restores of snapshots taken
/// before the node was heard from and after the reset: the times are kept with the reset, and a restore carries them
/// and the latest times they are taken from (docs/spec/time.md, "Claims and heartbeats signed before a reset").
@Test(.timeLimit(.minutes(1))) func eachNodesFloorHoldsAcrossARestartAndARestore() async throws {
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let beforeHeard = try snapshot(directory, "before-the-node-was-heard")
  let heard = Fleet.start - 1
  // Takes a heartbeat and a claim signed `later`, past the floor.
  let refusesUpToTheFloor = { (queue: JobQueue, later: Int64) async throws in
    await #expect(throws: QueueRejection.signedBeforeReset) {
      try await queue.claim(try fleet.claim(by: Fleet.mac, issuedAt: heard))
    }
    await #expect(throws: Never.self) {
      try await queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: later))
    }
    #expect(try await queue.claim(try fleet.claim(by: Fleet.mac, issuedAt: later)) == .noWork)
  }
  do {
    let opened = try await start(directory, fleet)
    _ = try await opened.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: heard))
    #expect(try await opened.queue.claim(try fleet.claim(by: Fleet.mac, issuedAt: heard)) == .noWork)
  }
  // Restored before the reset: the reset takes the node's floor from what the restore carried.
  try restore(beforeHeard, in: directory, fleet, at: Fleet.start)
  do {
    let opened = try await start(directory, fleet)
    try await resetAfterAnHourAhead(opened, fleet)
    // The node's last heartbeat is not restored, so only the floor refuses one signed then.
    await #expect(throws: QueueRejection.signedBeforeReset) {
      try await opened.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac, issuedAt: heard))
    }
    try await refusesUpToTheFloor(opened.queue, Fleet.start)
    _ = try opened.clockGuard.flush()
  }
  let afterTheReset = try snapshot(directory, "after-the-reset")
  do {
    let restarted = try await start(directory, fleet)
    try await refusesUpToTheFloor(restarted.queue, Fleet.start + 1)
  }
  for (offset, snapshot) in [beforeHeard, afterTheReset].enumerated() {
    try restore(snapshot, in: directory, fleet, at: Fleet.start + 1 + Int64(offset))
    let restored = try await start(directory, fleet)
    try await refusesUpToTheFloor(restored.queue, Fleet.start + 2 + Int64(offset))
  }
}

/// The coordinator's queue is told its guard's latest reset: a node that ran ahead with the coordinator is taken
/// again below its floor by a heartbeat naming a reset of its own signed since, while its claims wait for its clock
/// to pass the floor (docs/spec/time.md, "Claims and heartbeats signed before a reset").
@Test(.timeLimit(.minutes(1))) func aNodeThatRanAheadWithTheCoordinatorIsTakenAgainForItsOwnReset()
  async throws
{
  let fleet = try Fleet()
  let directory = try coordinatorState(fleet)
  let opened = try await start(directory, fleet)
  try await resetAfterAnHourAhead(opened, fleet) {
    _ = try await opened.queue.heartbeat(try fleet.heartbeat(by: Fleet.mac))
  }
  fleet.clock.advance(by: 10)
  let held = try await opened.queue.holdClockReset(
    try fleet.clockReset(for: Fleet.mac, replaces: Fleet.start + 3_600), for: Fleet.mac)
  let now = fleet.clock.unixSeconds
  _ = try await opened.queue.heartbeat(
    try fleet.heartbeat(
      by: Fleet.mac, clock: fleet.heartbeatClock(.ok, highWater: now, appliedReset: held.contentHash)))
  await #expect(throws: QueueRejection.signedBeforeReset) {
    try await opened.queue.claim(try fleet.claim(by: Fleet.mac))
  }
}

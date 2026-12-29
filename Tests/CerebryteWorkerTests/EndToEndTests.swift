import CerebryteAPI
import CerebryteCoordinator
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteQueue
@testable import CerebryteSessionClient
@testable import CerebryteStorage
@testable import CerebryteWorker

/// The coordinator as `serve` runs it, from its state directory on a loopback port, enrolled as a node the rosters list
/// with the coordinator role, and a worker as `run` starts it, from a state directory as enrollment leaves it,
/// reaching the coordinator through its session transport: heartbeats and reports in one session, claims in another. Both share
/// the fleet's wall clock. The worker's heartbeat cadence, back-off and task runs go by a manual clock that
/// ``until(_:)`` moves on, so a scenario takes as many heartbeats and claims as it needs; the coordinator waits
/// for claims in real time, at most the 1 s its roster allows unless a scenario asks for longer, so stopping it never
/// waits long.
private final class EndToEnd {
  let fleet: Fleet
  let coordinatorDirectory: TemporaryDirectory
  let workerDirectory: TemporaryDirectory
  let workerClock = ManualSleepClock()
  let workerLog = CapturedLog()
  let coordinatorLog = CapturedLog()
  /// The node the worker is, or is enrolled as.
  let node: String
  /// The coordinator's own key, which its sessions are opened with.
  let coordinatorKey: SoftwareCompositeSigningKey
  /// The enrollment its identity is pinned by: the same each time, as a restart repeats it.
  private let coordinatorEnrollment = UUID()
  private(set) var address: CoordinatorAddress
  private(set) var port: Int
  /// Once the worker has the coordinator's address, the coordinator keeps its port.
  private var portGiven = false
  /// Published in order; the last is the current roster.
  private(set) var rosters: [VerifiedRoster]
  private(set) var queue: JobQueue?
  private(set) var engine: WorkerEngine?
  /// When set, what lies between the worker and the coordinator's session operations: ``path`` for its control
  /// session, ``claimPath`` for its claim session. Every answer it is given is then recorded in ``answers``.
  let path: SessionPath?
  let claimPath: SessionPath?
  private(set) var answers: AnswerRecorder?
  /// The worker's safety limits.
  let limits: WorkerLimits
  /// The coordinator's session limits.
  let sessionSettings: SessionSettings
  private var coordinatorRun: Task<Void, any Error>?
  private var workerRun: Task<Void, Never>?

  /// A coordinator holding the genesis roster and its successor, which lists the worker's key, and a worker that
  /// has adopted it; or, `enrolling`, a worker with an empty state directory that enrolls as `node`, a node no
  /// roster lists yet. Its roster lets a claim wait `claimWaitSeconds` at most.
  fileprivate init(
    enrolling: Bool = false, node: String = "mac-10", through path: SessionPath? = nil,
    limits: WorkerLimits = .standard, sessionSettings: SessionSettings = SessionSettings(),
    claimWaitSeconds: Int64 = 1
  ) async throws {
    self.path = path
    claimPath = path.map { _ in
      SessionPath(limits: APICarrier<Client>.limits(claimWaitMaximumSeconds: claimWaitSeconds))
    }
    self.limits = limits
    self.sessionSettings = sessionSettings
    fleet = try Fleet()
    coordinatorDirectory = try TemporaryDirectory()
    workerDirectory = try TemporaryDirectory()
    self.node = enrolling ? node : Fleet.mac
    coordinatorKey = try SoftwareCompositeSigningKey()
    let coordinatorKey = coordinatorKey
    try fleet.writeTrustFile(in: coordinatorDirectory.path)
    let identity: NodeIdentity? =
      enrolling ? nil : try pinNode(in: workerDirectory.path, at: fleet.clock.unixSeconds)
    if !enrolling { try fleet.writeTrustFile(in: workerDirectory.path) }
    let enrolled = try fleet.successor(of: fleet.roster) { document in
      for index in document.identities.indices {
        switch document.identities[index].id {
        case Fleet.mac where identity != nil:
          document.identities[index].identityKey = RosterPublicKey(
            publicKey: identity?.publicKey.rawRepresentation ?? Data(),
            protection: KeyProtection(mldsa: .software, ecdsa: .software))
        case Fleet.agent:
          document.identities[index].bindings = [
            RoleBinding(role: "agent", scope: GrantScope(jobClasses: ["build"]), expires: nil)
          ]
        default:
          break
        }
      }
      document.identities.append(
        RosterIdentity(
          id: Self.coordinator, kind: .node, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: coordinatorKey.publicKey.rawRepresentation,
            protection: KeyProtection(mldsa: .software, ecdsa: .software)),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)], status: .active,
          expires: nil, capacityCaps: Fleet.defaultCaps))
      document.tiers = [
        RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "guarded", ceremony: .touch),
      ]
      document.scheduling = SchedulingBounds(
        maximumClaimWaitSeconds: TuningBound(min: 1, max: claimWaitSeconds),
        retryBackoffSeconds: BackoffBound(min: 1, max: 1, maxSteps: 3))
    }
    rosters = [fleet.roster, enrolled]
    port = try freeLoopbackPort()
    address = try CoordinatorAddress("http://127.0.0.1:\(port)")
  }

  /// Runs `body` against a fresh pair, its worker's sessions through `path` when given and its limits `limits`, its
  /// coordinator's session limits `sessionSettings` and its claims waiting `claimWaitSeconds` at most, and stops both
  /// whether or not it succeeds.
  static func scenario(
    through path: SessionPath? = nil, limits: WorkerLimits = .standard,
    sessionSettings: SessionSettings = SessionSettings(), claimWaitSeconds: Int64 = 1,
    _ body: (EndToEnd) async throws -> Void
  ) async throws {
    let pair = try await EndToEnd(
      through: path, limits: limits, sessionSettings: sessionSettings, claimWaitSeconds: claimWaitSeconds)
    do {
      try await pair.startCoordinator()
      for roster in pair.rosters { try await pair.publish(roster) }
      try await pair.startWorker()
      try await pair.until { await pair.engine?.heldRosterVersion == 2 }
      try await body(pair)
    } catch {
      await pair.stop()
      throw error
    }
    await pair.stop()
  }

  func stop() async {
    await stopWorker()
    await stopCoordinator()
  }

  // MARK: Processes

  /// Serves the coordinator on its port. Until the worker has been given the port, one taken since it was picked
  /// is replaced with a fresh one, served from the same queue. Once it has, the port is kept: whoever holds it is
  /// waited out for `rebindAttempts` tries, `rebindInterval` apart, and the first time it is named in the log.
  func startCoordinator() async throws {
    let opened = try await openQueue()
    let queue = opened.queue
    let clockGuard = opened.clockGuard
    let key = coordinatorKey
    for attempt in 1...(portGiven ? Self.rebindAttempts : 3) {
      let running = Flag()
      let application = try CoordinatorServer.makeApplication(
        queue: queue, clockGuard: clockGuard,
        alerts: AlertSink(metrics: queue.metrics, clock: fleet.clock, logger: Self.quiet),
        configuration: .init(port: port), sessionSettings: sessionSettings, responderKey: { _ in key },
        logger: coordinatorLog.logger,
        onServerRunning: { _ in running.set() })
      let ended = Flag()
      let run = Task {
        defer { ended.set() }
        try await application.run()
      }
      // The server says when it listens, and its run ends when the port is taken. Nothing is sent to the port to
      // learn which, since what holds it may accept a connection and never answer.
      try await eventually { running.isSet || ended.isSet }
      if running.isSet {
        coordinatorRun = run
        self.queue = queue
        return
      }
      let outcome = await run.result
      guard !portGiven else {
        guard case .failure(let error) = outcome, "\(error)".contains("Address already in use") else {
          try outcome.get()
          throw CoordinatorNotServing()
        }
        if attempt == 1 { await logPortHolders() }
        guard attempt < Self.rebindAttempts else { throw CoordinatorPortHeld(port: port, attempts: attempt) }
        print("coordinator port \(port) is in use: bind retry \(attempt) of \(Self.rebindAttempts - 1)")
        try await Task.sleep(for: Self.rebindInterval)
        continue
      }
      port = try freeLoopbackPort()
      address = try CoordinatorAddress("http://127.0.0.1:\(port)")
    }
    throw CoordinatorNotServing()
  }

  /// The attempts to bind a port the worker has been given, and the wait between them.
  private static let rebindAttempts = 51
  private static let rebindInterval = Duration.milliseconds(100)

  /// Writes to the log what holds the coordinator's port, as `lsof` names it; a missing or hung `lsof` is logged.
  private func logPortHolders() async {
    let lsof = Process()
    lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    lsof.arguments = ["-nP", "-i", ":\(port)"]
    let output = Pipe()
    lsof.standardOutput = output
    lsof.standardError = FileHandle.nullDevice
    do {
      try lsof.run()
    } catch {
      print("coordinator port \(port) is in use; lsof did not start: \(error)")
      return
    }
    for _ in 1...100 where lsof.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
    guard !lsof.isRunning else {
      lsof.terminate()
      print("coordinator port \(port) is in use; lsof did not finish in 5 s")
      return
    }
    let held = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    print("coordinator port \(port) is in use; lsof -nP -i :\(port):\n\(held)")
  }

  /// Opens the queue as `serve` does, once a coordinator stopped before has let go of the database.
  private func openQueue() async throws -> OpenedQueue {
    var opened: OpenedQueue?
    try await eventually {
      do throws(CoordinatorStartupError) {
        opened = try await CoordinatorServer.openQueue(
          stateDirectory: coordinatorDirectory.path, clocks: .coordinator(following: fleet.clock),
          sleeper: ContinuousClock(),
          alerts: { _ in }, metrics: .forTests(), logger: Self.quiet)
        return true
      } catch {
        // Matched by a guard, not by a `catch` pattern: Swift 6.2's ownership verifier crashes on the pattern form,
        // which rethrows the unmatched error from inside its borrow.
        guard error == .storage(.alreadyOpenInThisProcess) else { throw error }
        return false
      }
    }
    return try #require(opened)
  }

  /// Takes a snapshot of the stopped coordinator's database, as an operator would before a change; answers its name.
  func snapshotCoordinator() async throws -> String {
    var opened: Database?
    try await eventually {
      do throws(StorageError) {
        opened = try StateDatabase.open(
          CoordinatorDatabase.kind, in: coordinatorDirectory.path, at: fleet.clock.unixSeconds)
        return true
      } catch {
        guard error == .alreadyOpenInThisProcess else { throw error }
        return false
      }
    }
    let database = try #require(opened)
    let directory = coordinatorDirectory.path
    let now = fleet.clock.unixSeconds
    return try database.withConnection { connection in
      try Snapshots.take(
        of: connection, kind: CoordinatorDatabase.kind, in: directory, label: "manual", at: now)
    }
  }

  /// Puts the stopped coordinator's database back to `snapshot`, as `restore-snapshot` does.
  func restoreCoordinator(to snapshot: String) async throws {
    try await eventually {
      do throws(StorageError) {
        _ = try Snapshots.restore(
          CoordinatorDatabase.kind, in: coordinatorDirectory.path, snapshot: snapshot,
          at: fleet.clock.unixSeconds, trust: fleet.fleetTrust)
        return true
      } catch {
        guard error == .alreadyOpenInThisProcess else { throw error }
        return false
      }
    }
  }

  func stopCoordinator() async {
    coordinatorRun?.cancel()
    _ = await coordinatorRun?.result
    coordinatorRun = nil
    queue = nil
  }

  /// Stops the coordinator with a second descriptor of its listener open, as a program being started as it closes
  /// would hold one, requires that descriptor to be its only listener left on the port once the stop returns, and
  /// closes it 200 ms after that; answers what is set just before it is closed.
  func stopCoordinatorKeepingItsListenerOpen() async throws -> Flag {
    let listener = try #require(try listeningDescriptors(on: port).first)
    let kept = dup(listener)
    try #require(kept >= 0)
    await stopCoordinator()
    let left = try? listeningDescriptors(on: port)
    let closed = Flag()
    Task {
      try? await Task.sleep(for: .milliseconds(200))
      closed.set()
      close(kept)
    }
    try #require(left == [kept], "listening on the port once the coordinator stopped: \(left ?? [])")
    return closed
  }

  /// Opens the worker as `run` does, once a worker stopped before has let go of the database.
  func startWorker() async throws {
    portGiven = true
    var opened: WorkerEngine?
    try await eventually {
      do throws(WorkerStartupError) {
        let detector = FixedCapacityDetector(physicalMemoryBytes: 32 << 30, processorCount: 8, hasGPU: false)
        if let path, let claimPath {
          let answers = AnswerRecorder(
            SessionCoordinatorTransport(
              control: APICarrier(
                api: Client(serverURL: address.url, transport: path), logger: workerLog.logger),
              claim: APICarrier(
                api: Client(serverURL: address.url, transport: claimPath), logger: workerLog.logger),
              serverURL: address.url, logger: workerLog.logger),
            path: path)
          self.answers = answers
          opened = try await WorkerStartup.open(
            stateDirectory: workerDirectory.path, coordinator: address, transport: answers,
            systemReserveBytes: nil, alertThresholds: .standard, limits: limits, detector: detector,
            memory: FakeMemoryWatch(), clocks: .worker(following: fleet.clock), clock: workerClock,
            logger: workerLog.logger)
        } else {
          opened = try await WorkerStartup.open(
            stateDirectory: workerDirectory.path, coordinator: address, systemReserveBytes: nil,
            alertThresholds: .standard, limits: limits, detector: detector, memory: FakeMemoryWatch(),
            clocks: .worker(following: fleet.clock), clock: workerClock, logger: workerLog.logger)
        }
        return true
      } catch {
        guard error == .storage(.alreadyOpenInThisProcess) else { throw error }
        return false
      }
    }
    let engine = try #require(opened)
    workerRun = Task { try? await engine.run() }
    self.engine = engine
  }

  func stopWorker() async {
    // A frame held on a path would keep the worker from stopping.
    for path in [path, claimPath] { path?.release() }
    workerRun?.cancel()
    await workerRun?.value
    workerRun = nil
    engine = nil
  }

  /// Moves the worker's clock on, a heartbeat interval at a time, until `condition` holds.
  func until(_ condition: () async throws -> Bool) async throws {
    try await eventually {
      if try await condition() { return true }
      workerClock.advance(by: .seconds(JobObjects.heartbeatInterval + 1))
      try await Task.sleep(for: .milliseconds(10))
      return false
    }
  }

  /// Moves the worker's clock on, a heartbeat interval at a time, until `condition` holds, each time once the worker
  /// is idle, as `idle(running:)` says: the clock never runs ahead of what the worker has done with the step before,
  /// however slowly it runs.
  func untilIdle(running: Bool = false, _ condition: () async throws -> Bool) async throws {
    try await eventually {
      try await idle(running: running)
      if try await condition() { return true }
      workerClock.advance(by: .seconds(JobObjects.heartbeatInterval + 1))
      return false
    }
  }

  /// Waits until the worker sleeps in each of its loops, and in the task it runs when `running`, so no request
  /// is in flight.
  func quiescent(running: Bool) async throws {
    try await eventually { workerClock.sleeperCount >= (running ? 4 : 3) }
  }

  /// Waits until the worker sleeps in every loop, and in both of the tasks of the run when `running`, and none of its
  /// session's requests waits for an answer: then nothing is sent until its clock moves.
  func idle(running: Bool) async throws {
    let answers = try #require(answers)
    try await eventually { workerClock.sleeperCount == (running ? 6 : 4) && answers.inFlight == 0 }
  }

  /// One heartbeat and one claim, at least, with nothing running.
  func round() async throws {
    workerClock.advance(by: .seconds(JobObjects.heartbeatInterval + 1))
    try await quiescent(running: false)
  }

  // MARK: The operator's side

  static let quiet = Logger(label: "end-to-end") { _ in SwiftLogNoOpLogHandler() }

  /// The coordinator's node id.
  static let coordinator = "coordinator-1"

  /// Sends one signed object, or none, and answers the status.
  func send(
    _ method: String, _ path: String, _ object: Data? = nil, timeout: TimeInterval = 60
  ) async throws -> Int {
    try await exchange(method, path, object, timeout: timeout).status
  }

  /// Sends one signed object, or none, and answers the status and the body.
  func exchange(
    _ method: String, _ path: String, _ object: Data? = nil, timeout: TimeInterval = 60
  ) async throws -> (status: Int, body: Data) {
    try await httpExchange(address.url, method, path, object, timeout: timeout)
  }

  /// Sends one signed object in a session of its signer's, as a client sends it: through the coordinator's session
  /// operations, in a session opened under the current roster for the one request and closed after. Answers the
  /// status of the response in the session.
  func sendInSession(_ method: String, _ path: String, _ object: Data) async throws -> Int {
    guard case .rosterKey(let signer) = try SignedObject(parsing: object).header.signer else {
      throw NoRosterSigner()
    }
    let roster = rosters[rosters.count - 1]
    let initiator = try SessionInitiator(
      identity: SessionIdentity(id: signer, key: fleet.key(signer)), responder: Self.coordinator,
      roster: roster,
      highestEpochSeen: roster.document.epoch, clock: fleet.clock)
    let accepted = try await httpExchange(address.url, "POST", "/sessions", initiator.hello)
    try #require(accepted.status == 200)
    let (session, finish) = try initiator.accept(accepted.body)
    try #require(try await exchange(frame: finish).status == 204)
    let sealed = try session.seal(
      SessionRequest(method: method, path: path, contentType: signedObjectMediaType, body: object))
    let answered = try await exchange(frame: sealed)
    try #require(answered.status == 200)
    guard case .response(let response) = try session.open(answered.body) else { throw SessionClosed() }
    if let close = session.close() { _ = try await exchange(frame: close) }
    return response.status
  }

  /// Sends one session frame, and answers the status and the body.
  private func exchange(frame: Data) async throws -> (status: Int, body: Data) {
    try await httpExchange(address.url, "POST", "/sessions/frames", frame, contentType: sessionFrameMediaType)
  }

  /// The prekeys a submitter reads from the directory, each checked against the current roster.
  func directory(by submitter: String) async throws -> DirectoryPrekeys {
    struct Reply: Decodable {
      let prekeys: [Data]
    }
    let request = try fleet.directoryRequest(by: submitter, rosterVersion: rosterVersion)
    let (status, body) = try await exchange("POST", "/directory", request)
    #expect(status == 200)
    let roster = rosters[rosters.count - 1]
    return DirectoryPrekeys(
      try JSONDecoder().decode(Reply.self, from: body).prekeys, under: roster,
      highestEpochSeen: roster.document.epoch, clock: fleet.clock)
  }

  /// `payload` sealed, as a submitter seals it, to the recipients of `schedule` under the current roster, from the
  /// directory once it holds the worker's prekey.
  func seal(
    _ payload: Data, for schedule: Schedule, by submitter: String, uniqueID: UUID,
    onlyTo chosen: Set<String>? = nil
  ) async throws -> Data {
    let roster = rosters[rosters.count - 1]
    var prekeys: [VerifiedPrekey] = []
    try await until {
      prekeys = try await directory(by: submitter).prekeys
      return prekeys.contains { $0.node == node }
    }
    let selection = RecipientSelection(
      for: try JobSpecBody(schedule: schedule, payload: Data()).validated(), in: roster, prekeys: prekeys,
      at: fleet.clock.unixSeconds)
    return try SealedBox.seal(
      payload, to: selection.recipients.filter { chosen?.contains($0.id) ?? true },
      binding: JobPayloadSeal.binding(
        fleetID: Fleet.fleetID, signer: .rosterKey(submitter), uniqueID: uniqueID))
  }

  /// Appends `roster`, published by someone else, as the current one.
  func adopt(_ roster: VerifiedRoster) { rosters.append(roster) }

  /// Publishes `roster` and, when `checkpointed`, its checkpoint, and pins the coordinator's identity, as its
  /// enrollment does, once a roster lists it.
  func publish(_ roster: VerifiedRoster, checkpointed: Bool = true) async throws {
    #expect(try await send("PUT", "/roster", roster.encoded) == 200)
    if checkpointed { try await publishCheckpoint(of: roster) }
    guard let queue, roster.document.identities.contains(where: { $0.id == Self.coordinator }) else { return }
    let pinning = try await queue.pinCoordinatorIdentity(
      nodeID: Self.coordinator, publicKey: coordinatorKey.publicKey, requestID: coordinatorEnrollment)
    guard case .pinned = pinning else { throw CoordinatorNotPinned() }
  }

  /// Publishes a checkpoint of `roster`, issued now.
  func publishCheckpoint(of roster: VerifiedRoster) async throws {
    #expect(try await send("PUT", "/roster/checkpoint", fleet.checkpoint(of: roster)) == 200)
  }

  /// Publishes the current roster's successor with `change` applied, and, when `checkpointed`, its checkpoint.
  func publishNext(checkpointed: Bool = true, _ change: (inout RosterDocument) -> Void) async throws {
    let next = try fleet.successor(of: rosters[rosters.count - 1], change)
    try await publish(next, checkpointed: checkpointed)
    rosters.append(next)
  }

  /// Publishes a successor that changes nothing of the worker's or the coordinator's, with no checkpoint, and waits
  /// until the worker adopts it from a heartbeat's reply: it then holds a roster no checkpoint names, past every
  /// staleness bound, with its session open.
  func goStale(running: Bool = false) async throws {
    // The scenario waits only for the roster the directory delivers, which comes before the first handshake. Both
    // sessions open first: a handshake under the roster published here would catch up through the directory.
    try await untilIdle(running: running) {
      try counted("worker_sessions_opened_total", ["session": "control", "result": "opened"]) >= 1
        && counted("worker_sessions_opened_total", ["session": "claim", "result": "opened"]) >= 1
    }
    try await publishNext(checkpointed: false) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.agent {
        document.identities[index].bindings = [RoleBinding(role: "agent", scope: nil, expires: nil)]
      }
    }
    try await untilIdle(running: running) { await engine?.heldRosterVersion == rosterVersion }
    let adopted = workerLog.entries("roster_adopted").filter {
      $0.metadata["version"]?.description == "\(rosterVersion)"
    }
    #expect(adopted.map { $0.metadata["source"]?.description } == ["heartbeat"])
  }

  /// Restarts the coordinator, so it no longer holds the worker's session, and has the worker's next frame reach
  /// the restarted one, which answers it `session_unknown`.
  func restartCoordinator() async throws {
    try await idle(running: false)
    await stopCoordinator()
    try await startCoordinator()
    for path in [path, claimPath] { try #require(path).reconnect() }
  }

  var rosterVersion: UInt64 { rosters[rosters.count - 1].rosterVersion }

  /// A diagnostic job by `submitter`, submitted; answers its job id.
  func submit(
    runSeconds: Int64, exitCode: Int64 = 0, maxRuntimeSeconds: Int64 = 90_000, tiers: [String]? = nil,
    retrySafety: RetrySafety = .idempotent, by submitter: String = Fleet.laptop, touched: Bool = false,
    onlyTo chosen: Set<String>? = nil
  ) async throws -> String {
    let schedule = Schedule(
      jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
      retrySafety: retrySafety, maxRuntimeSeconds: maxRuntimeSeconds)
    let payload = try fleet.encode(
      JobPayload(tiers: tiers, task: .diagnostic(DiagnosticTask(runSeconds: runSeconds, exitCode: exitCode))))
    let uniqueID = SignedObjectHeader.newUniqueID()
    let body = JobSpecBody(
      schedule: schedule,
      payload: try await seal(payload, for: schedule, by: submitter, uniqueID: uniqueID, onlyTo: chosen))
    let spec = try fleet.sign(
      .jobSpec, body: fleet.encode(body), by: submitter, lifetime: 3600, uniqueID: uniqueID,
      rosterVersion: rosterVersion, presenceKey: touched ? fleet.laptopPresenceKey : nil)
    #expect(try await sendInSession("POST", "/jobs", spec) == 201)
    return try SignedObject(parsing: spec).contentHash.lowercaseHex
  }

  /// A cancel of `jobID` by `signer`, issued at `issuedAt`, sent; answers the status.
  func cancel(_ jobID: String, by signer: String = Fleet.laptop, issuedAt: Int64? = nil) async throws -> Int {
    let cancel = try fleet.sign(
      .jobCancel, body: fleet.encode(CancelBody(jobID: jobID)), by: signer, issuedAt: issuedAt, lifetime: 300,
      rosterVersion: rosterVersion)
    return try await sendInSession("POST", "/jobs/\(jobID)/cancel", cancel)
  }

  // MARK: State on each side

  func job(_ jobID: String, of submitter: String = Fleet.laptop) async throws -> JobRecord {
    try await #require(queue).job(jobID, for: submitter)
  }

  func state(_ jobID: String) async throws -> JobState { try await job(jobID).state }

  /// The result the coordinator holds for the job.
  func result(_ jobID: String) async throws -> ResultBody {
    let object = try #require(try await job(jobID).resultObject)
    return try JSONDecoder().decode(ResultBody.self, from: try SignedObject(parsing: object).body)
  }

  var database: Database {
    get async throws {
      let engine = try #require(engine)
      return await engine.environment.database
    }
  }

  func phase(_ jobID: String, attempt: Int64 = 1) async throws -> AttemptPhase? {
    try await database.withConnection {
      try $0.attempt(AttemptReference(jobID: jobID, attempt: attempt))
    }?.phase
  }

  /// Waits, without moving the worker's clock, for the worker to record the coordinator's answer to its result:
  /// the coordinator holds the result before its answer reaches the worker, so the job's state comes first.
  func answerRecorded(_ jobID: String) async throws {
    try await eventually { try await phase(jobID) == .reported }
  }

  /// Running at the coordinator, and executing at the worker.
  func isRunning(_ jobID: String, attempt: Int64 = 1) async throws -> Bool {
    let state = try await state(jobID)
    let phase = try await phase(jobID, attempt: attempt)
    return state == .running && phase == .executing
  }

  func events() async throws -> [WorkerEvent] { try await database.withConnection { try $0.events() } }

  /// The worker's events of `kind` for the job's attempt.
  func events(_ kind: WorkerEventKind, of jobID: String, attempt: Int64 = 1) async throws -> Int {
    try await events().filter {
      $0.event == kind && $0.reference == AttemptReference(jobID: jobID, attempt: attempt)
    }
    .count
  }

  /// How many times the worker's `session` ended and was opened again, for each reason it did.
  func reopenReasons(of session: WorkerSessionLabel = .control) throws -> [String: Double] {
    var reasons: [String: Double] = [:]
    for reason in SessionEndLabel.allCases {
      let count = try counted(
        "worker_session_reopens_total", ["session": session.rawValue, "reason": reason.rawValue])
      if count > 0 { reasons[reason.rawValue] = count }
    }
    return reasons
  }

  /// Why each of the worker's `session`s ended, in order, as its `session_closed` lines log it.
  func closedReasons(of session: WorkerSessionLabel = .control) -> [String] {
    workerLog.entries("session_closed").filter { $0.metadata["session"]?.description == session.rawValue }
      .compactMap { $0.metadata["reason"]?.description }
  }

  /// The worker's count of `family`, summed over the series whose labels include `labels`.
  func counted(_ family: String, _ labels: [String: String] = [:]) throws -> Double {
    let snapshot = try #require(engine).metrics.snapshot(collectedAt: 0)
    let exported = try #require(MetricCatalog.family(named: family)).exportedName
    let samples = snapshot.families.first { $0.name == exported }?.samples ?? []
    return samples.filter { sample in labels.allSatisfy { sample.labels[$0.key] == $0.value } }
      .reduce(0) { $0 + ($1.value ?? 0) }
  }
}

/// What lies between the worker and the coordinator's session operations. It carries each call on and records its
/// operation, and, armed, stands in for a party on the path for the request frames that follow: one that reads each
/// frame's type, which travels in the clear, and nothing sealed.
final class SessionPath: ClientTransport {
  enum Interference: Sendable {
    /// The frame is carried on, and its answer replaced by this plain one.
    case forge(status: HTTPResponse.Status, contentType: String, body: Data)
    /// The frame is carried on, and its answer lost as the connection closes.
    case drop
    /// The frame never leaves: the connection is refused.
    case refuse
    /// The frame waits on the path until ``SessionPath/release()``, then is carried on.
    case hold
    /// The frame is carried on, and its connection closed once `when` holds while its answer is awaited. A frame
    /// answered first is carried as any other, and the next request frame is cut instead.
    case cut(when: @Sendable () async -> Bool)
  }

  private struct State {
    var operations: [String] = []
    var requestFrames = 0
    var interference: Interference?
    var remaining = 0
    var interfered = 0
    var cuts = 0
    var held: [CheckedContinuation<Void, Never>] = []
    var refusesDirectory = false
    var closeInterference: Interference?
    var closesRemaining = 0
    var closesInterfered = 0
  }

  private let limits: URLSessionClientTransport.Limits
  private let carrier: Mutex<URLSessionClientTransport>
  private let state = Mutex(State())

  /// - Parameter limits: what the connections carry and how long each request may take.
  init(limits: URLSessionClientTransport.Limits = APICarrier<Client>.limits) {
    self.limits = limits
    carrier = Mutex(Self.connection(limits))
  }

  private static func connection(_ limits: URLSessionClientTransport.Limits) -> URLSessionClientTransport {
    URLSessionClientTransport(configuration: .ephemeral, limits: limits)
  }

  /// Carries what follows on new connections. One kept open to a coordinator stopped since fails the next frame
  /// sent on it before any coordinator reads it.
  func reconnect() { carrier.withLock { [limits] in $0 = Self.connection(limits) } }

  /// Every operation carried or interfered with, in order.
  var operations: [String] { state.withLock { $0.operations } }
  /// The request frames carried or interfered with so far.
  var requestFrames: Int { state.withLock { $0.requestFrames } }
  /// The request frames interfered with so far.
  var interfered: Int { state.withLock { $0.interfered } }
  /// The frames whose connection was closed while their answer was awaited.
  var cuts: Int { state.withLock { $0.cuts } }
  /// The frames held on the path.
  var held: Int { state.withLock { $0.held.count } }
  /// The `close` frames interfered with so far.
  var closesInterfered: Int { state.withLock { $0.closesInterfered } }

  /// Carries on every frame held.
  func release() {
    for frame in state.withLock({ state in
      defer { state.held = [] }
      return state.held
    }) { frame.resume() }
  }

  /// Interferes with the next `frames` request frames, or every one until ``stop()``.
  func interfere(_ interference: Interference, frames: Int = .max) {
    state.withLock {
      $0.interference = interference
      $0.remaining = frames
    }
  }

  func stop() { state.withLock { $0.remaining = 0 } }

  /// Interferes with the next `frames` `close` frames, apart from the request frames.
  func interfereWithCloses(_ interference: Interference, frames: Int) {
    state.withLock {
      $0.closeInterference = interference
      $0.closesRemaining = frames
    }
  }

  /// Refuses the connection for every directory read from now on, as a coordinator gone from the network would.
  func refuseDirectory() { state.withLock { $0.refusesDirectory = true } }

  func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    var body = body
    var interference: Interference?
    if operationID == "exchangeSessionFrame", let sent = body {
      let frame = try await Data(collecting: sent, upTo: 1 << 20)
      body = HTTPBody(frame)
      // `u16 version || u8 type || ...`: type 2 is a request, 4 a close.
      let type = frame.count > 2 ? frame[frame.startIndex + 2] : 0
      let isRequest = type == 2
      interference = state.withLock { state in
        if type == 4, state.closesRemaining > 0 {
          state.closesRemaining -= 1
          state.closesInterfered += 1
          return state.closeInterference
        }
        if isRequest { state.requestFrames += 1 }
        guard isRequest, state.remaining > 0 else { return nil }
        state.remaining -= 1
        state.interfered += 1
        return state.interference
      }
    }
    let refused = state.withLock { state in
      state.operations.append(operationID)
      return state.refusesDirectory && operationID == "readDirectory"
    }
    if refused { throw RequestNotSent() }
    let carrier = carrier.withLock { $0 }
    switch interference {
    case nil:
      return try await carrier.send(request, body: body, baseURL: baseURL, operationID: operationID)
    case .refuse:
      throw RequestNotSent()
    case .drop:
      _ = try await carrier.send(request, body: body, baseURL: baseURL, operationID: operationID)
      throw URLError(.networkConnectionLost)
    case .forge(let status, let contentType, let forged):
      _ = try await carrier.send(request, body: body, baseURL: baseURL, operationID: operationID)
      return (HTTPResponse(status: status, headerFields: [.contentType: contentType]), HTTPBody(forged))
    case .hold:
      await withCheckedContinuation { frame in state.withLock { $0.held.append(frame) } }
      return try await carrier.send(request, body: body, baseURL: baseURL, operationID: operationID)
    case .cut(let when):
      return try await carryAndCut(
        request, body: body, baseURL: baseURL, operationID: operationID, through: carrier, when: when)
    }
  }

  /// Carries the frame on, and closes its connection, by canceling the request, once `when` holds while its answer is
  /// awaited; a frame answered first is answered as any other, and the interference armed again for the next.
  private func carryAndCut(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
    through carrier: URLSessionClientTransport, when: @Sendable () async -> Bool
  ) async throws -> (HTTPResponse, HTTPBody?) {
    let answered = Flag()
    let exchange = Task {
      defer { answered.set() }
      return try await carrier.send(request, body: body, baseURL: baseURL, operationID: operationID)
    }
    while !answered.isSet {
      if await when() {
        exchange.cancel()
        do {
          return try await exchange.value
        } catch {
          state.withLock { $0.cuts += 1 }
          throw error
        }
      }
      try await Task.sleep(for: .milliseconds(1))
    }
    state.withLock {
      $0.remaining += 1
      $0.interfered -= 1
    }
    return try await exchange.value
  }
}

/// The worker's transport as its engine sees it: every answer the engine was given, in order, with its request's
/// operation. Asked to, it has the path interfere with the frame of one request, arming it in the session's turn as
/// the request is made, so the next request frame on the path is that request's.
final class AnswerRecorder: CoordinatorTransport, EnrollmentTransport {
  private let transport: SessionCoordinatorTransport
  private let path: SessionPath
  private let given = Mutex<[(operation: String, answer: CoordinatorAnswer)]>([])
  private let planned = Mutex<[String: SessionPath.Interference]>([:])
  private let sending = Mutex(0)

  init(_ transport: SessionCoordinatorTransport, path: SessionPath) {
    self.transport = transport
    self.path = path
  }

  var answers: [(operation: String, answer: CoordinatorAnswer)] { given.withLock { $0 } }

  /// The requests sent and not yet answered.
  var inFlight: Int { sending.withLock { $0 } }

  /// The answers given to requests for `operation`, in order.
  func answers(to operation: String) -> [CoordinatorAnswer] {
    answers.filter { $0.operation == operation }.map(\.answer)
  }

  /// Has the path interfere with the frame of the next request for `operation`, and that one only.
  func interfere(_ interference: SessionPath.Interference, withNext operation: String) {
    planned.withLock { $0[operation] = interference }
  }

  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    sending.withLock { $0 += 1 }
    defer { sending.withLock { $0 -= 1 } }
    guard planned.withLock({ $0[request.operation] }) != nil else {
      let answer = await transport.send(request)
      given.withLock { $0.append((request.operation, answer)) }
      return answer
    }
    do {
      return try await send(making: { (request, ()) }).0
    } catch {
      Issue.record(error)
      return .notSent
    }
  }

  func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made) {
    sending.withLock { $0 += 1 }
    defer { sending.withLock { $0 -= 1 } }
    let (answer, made) = try await transport.send(making: { [self] in
      let (request, made) = try await make()
      if let interference = planned.withLock({ $0.removeValue(forKey: request.operation) }) {
        path.interfere(interference, frames: 1)
      }
      return (request, (request.operation, made))
    })
    path.stop()
    given.withLock { $0.append((made.0, answer)) }
    return (answer, made.1)
  }

  func serve(_ engine: WorkerEngine) { transport.serve(engine) }

  func renewClaimSession() async { await transport.renewClaimSession() }

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await transport.send(call) }
}

extension CoordinatorRequest {
  var operation: String {
    switch self {
    case .heartbeat: "heartbeat"
    case .claim: "claim"
    case .start: "start"
    case .result: "result"
    case .publishPrekey: "prekey"
    case .reportMetrics: "metrics"
    }
  }
}

extension CoordinatorAnswer {
  /// The coordinator's times of the exchange this answer says it made.
  var times: CoordinatorTimes? {
    switch self {
    case .heartbeat(let reply): reply.clock
    case .refused(let problem): problem.clock
    case .offer, .noOffer, .accepted, .prekeyHeld, .unreachable, .notSent, .heldBack: nil
    }
  }
}

private let signedObjectMediaType = "application/vnd.cerebryte.signed-object"
private let sessionFrameMediaType = "application/vnd.cerebryte.session-frame"

/// Sends one object, a signed one unless `contentType` says otherwise, or none, to `path` under `base`, and answers
/// the status and the body.
private func httpExchange(
  _ base: URL, _ method: String, _ path: String, _ object: Data? = nil, timeout: TimeInterval = 60,
  contentType: String = signedObjectMediaType
) async throws -> (status: Int, body: Data) {
  var request = URLRequest(url: base.appending(path: path))
  request.httpMethod = method
  request.timeoutInterval = timeout
  if let object {
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    request.httpBody = object
  }
  let (body, response) = try await URLSession.shared.data(for: request)
  return (try #require(response as? HTTPURLResponse).statusCode, body)
}

/// A free TCP port on 127.0.0.1, found by binding to port 0 and closing again.
private func freeLoopbackPort() throws -> Int {
  let descriptor = socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
  defer { close(descriptor) }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  var length = socklen_t(MemoryLayout<sockaddr_in>.size)
  let bound = withUnsafeMutablePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
      bind(descriptor, address, length) == 0 && getsockname(descriptor, address, &length) == 0
    }
  }
  guard bound else { throw POSIXError(.EADDRNOTAVAIL) }
  return Int(UInt16(bigEndian: address.sin_port))
}

/// A socket bound to `port` on the loopback, as another process's would be, until it is closed; answers its
/// descriptor.
private func holdLoopbackPort(_ port: Int) throws -> Int32 {
  let descriptor = socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
  // As the listener's own, so that the connections the stopped coordinator left do not keep this one from binding.
  var reuse: Int32 = 1
  setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = UInt16(port).bigEndian
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  let bound = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
    }
  }
  guard bound else {
    close(descriptor)
    throw POSIXError(.EADDRINUSE)
  }
  return descriptor
}

/// A socket bound to `port` on the loopback, as ``holdLoopbackPort(_:)`` answers it, once nothing else holds the
/// port, tried every millisecond for 5 s at most. A socket this process closes can keep its port a moment longer: a
/// program being started as it closes can keep it open until the program's exec closes it.
private func holdLoopbackPort(onceFree port: Int) async throws -> Int32 {
  let deadline = ContinuousClock.now.advanced(by: .seconds(5))
  var attempts = 0
  while true {
    attempts += 1
    if let held = try? holdLoopbackPort(port) { return held }
    guard ContinuousClock.now < deadline else { throw CoordinatorPortHeld(port: port, attempts: attempts) }
    try await Task.sleep(for: .milliseconds(1))
  }
}

/// The descriptors of this process bound to `port` of 127.0.0.1 with no peer, as its listener there is.
private func listeningDescriptors(on port: Int) throws -> [Int32] {
  let needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
  guard needed > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
  // Room for descriptors opened since it was asked.
  var descriptors = [proc_fdinfo](
    repeating: proc_fdinfo(), count: 2 * Int(needed) / MemoryLayout<proc_fdinfo>.size)
  let listed = descriptors.withUnsafeMutableBytes { buffer in
    proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
  }
  guard listed > 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
  return descriptors.prefix(Int(listed) / MemoryLayout<proc_fdinfo>.size)
    .filter { $0.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.map(\.proc_fd).filter { descriptor in
      var address = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let named = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getsockname(descriptor, $0, &length) == 0
        }
      }
      // A listener has no peer; a connection to the port, or from it, has one.
      var peer = sockaddr_storage()
      var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let connected = withUnsafeMutablePointer(to: &peer) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          getpeername(descriptor, $0, &peerLength) == 0
        }
      }
      return named && !connected && address.sin_family == sa_family_t(AF_INET)
        && address.sin_addr.s_addr == inet_addr("127.0.0.1")
        && Int(UInt16(bigEndian: address.sin_port)) == port
    }
}

/// Set once, from any task.
private final class Flag: Sendable {
  private let value = Mutex(false)

  var isSet: Bool { value.withLock { $0 } }

  func set() { value.withLock { $0 = true } }
}

/// The device showed no words to compare.
private struct NoWordsShown: Error {}

/// The coordinator stopped without serving.
private struct CoordinatorNotServing: Error {}

/// Something else held the coordinator's port, which the worker has, through every try to bind it.
private struct CoordinatorPortHeld: Error, CustomStringConvertible {
  let port: Int
  let attempts: Int
  var description: String { "port \(port) stayed in use through \(attempts) tries to bind it" }
}

private struct CoordinatorNotPinned: Error {}

/// A signed object that names no roster identity as its signer.
private struct NoRosterSigner: Error {}

/// The coordinator closed the session instead of answering in it.
private struct SessionClosed: Error {}

/// A socket listening on `port` of 127.0.0.1, so nothing else can serve there.
private func listening(on port: Int) throws -> Int32 {
  let descriptor = socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  address.sin_port = in_port_t(UInt16(port).bigEndian)
  let bound = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
      bind(descriptor, address, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 && listen(descriptor, 1) == 0
    }
  }
  guard bound else {
    close(descriptor)
    throw POSIXError(.EADDRINUSE)
  }
  return descriptor
}

// MARK: Scenarios

/// A port taken between being picked and the coordinator binding it is replaced, while the worker has not been
/// given it yet.
@Test(.timeLimit(.minutes(1))) func aCoordinatorPortTakenBeforeTheWorkerStartsIsReplaced() async throws {
  let pair = try await EndToEnd()
  let taken = pair.port
  let listener = try listening(on: taken)
  defer { close(listener) }
  do {
    try await pair.startCoordinator()
    #expect(pair.port != taken)
    #expect(pair.address.url.port == pair.port)
    #expect(try await pair.send("GET", "/health") == 200)
  } catch {
    await pair.stop()
    throw error
  }
  await pair.stop()
}

@Test(.timeLimit(.minutes(1))) func aJobRunsToSuccessOverHTTP() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    #expect(try await pair.result(job).outcome == .succeeded)
    #expect(try await pair.result(job).exitCode == 0)
    try await pair.answerRecorded(job)
  }
}

@Test(.timeLimit(.minutes(1))) func aJobThatExitsNonZeroFails() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 5, exitCode: 3)
    try await pair.until { try await pair.state(job) == .failed }
    #expect(try await pair.result(job) == ResultBody(jobID: job, attempt: 1, outcome: .failed, exitCode: 3))
  }
}

/// The coordinator relays the submitter's cancel with a heartbeat reply; the worker verifies it and stops.
@Test(.timeLimit(.minutes(1))) func aCancelStopsARunningJob() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 86_400)
    try await pair.until { try await pair.isRunning(job) }
    #expect(try await pair.cancel(job) == 200)
    try await pair.until { try await pair.state(job) == .canceled }
    #expect(try await pair.result(job).outcome == .canceled)
    #expect(try await pair.events().contains { $0.event == .cancelObeyed })
  }
}

/// A cancel that expired before the worker heard of it is refused there and the job runs on; a newer cancel the
/// coordinator holds instead stops it.
@Test(.timeLimit(.minutes(1))) func aNewerCancelReplacesOneThatExpiredWhileHeld() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 86_400)
    try await pair.until { try await pair.isRunning(job) }
    try await pair.quiescent(running: true)
    // Still within the verifiers' clock tolerance when sent, past it a second later.
    let now = pair.fleet.clock.unixSeconds
    #expect(try await pair.cancel(job, issuedAt: now - 300 - SignedObjectVerifier.clockTolerance + 1) == 200)
    pair.fleet.clock.advance(by: 2)
    try await pair.until { !pair.workerLog.entries("cancel_refused").isEmpty }
    #expect(pair.workerLog.entries("cancel_refused").first?.metadata["reason"] == "expired")
    #expect(try await pair.state(job) == .cancelRequested)
    #expect(try await pair.phase(job) == .executing)
    #expect(try await pair.cancel(job) == 200)
    try await pair.until { try await pair.state(job) == .canceled }
  }
}

/// A cancel by anyone but the submitter is refused at the coordinator and never reaches the worker.
@Test(.timeLimit(.minutes(1))) func aCancelByAnotherIdentityIsRefusedAndTheJobRunsOn() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 60)
    try await pair.until { try await pair.isRunning(job) }
    #expect(try await pair.cancel(job, by: Fleet.phone) == 404)
    try await pair.until { try await pair.state(job) == .succeeded }
    #expect(try await !pair.events().contains { $0.event == .cancelObeyed || $0.event == .cancelRefused })
  }
}

@Test(.timeLimit(.minutes(1))) func aJobPastItsMaximumRuntimeIsStoppedAsFailed() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 600, maxRuntimeSeconds: 30)
    try await pair.until { try await pair.state(job) == .failed }
    #expect(
      try await pair.result(job)
        == ResultBody(jobID: job, attempt: 1, outcome: .failed, reason: "max_runtime_exceeded"))
  }
}

/// A result finished while the coordinator is down waits in the outbox, and is delivered once it serves again
/// from the same database.
@Test(.timeLimit(.minutes(1))) func aResultFinishedWhileTheCoordinatorIsDownIsDeliveredAfterItRestarts()
  async throws
{
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 60)
    try await pair.until { try await pair.isRunning(job) }
    await pair.stopCoordinator()
    try await pair.until {
      let pending = try await pair.database.withConnection { try $0.pendingResults() }
      return try await pair.phase(job) == .finished && pending.count == 1
    }
    try await pair.startCoordinator()
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
  }
}

/// An attempt that was executing when the worker stopped is reported as an infrastructure failure after its
/// restart, never run again, and the coordinator retries the job as a new attempt.
@Test(.timeLimit(.minutes(1))) func anAttemptCutShortByAWorkerRestartIsRetried() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 300)
    try await pair.until { try await pair.isRunning(job) }
    await pair.stopWorker()
    // The claim the stopped worker left waits out its 1 s at the coordinator; the retry offered to it would be
    // lost until the offer timed out, on a wall clock this test holds still.
    try await eventually { await pair.queue?.waitingClaims == 0 }
    try await pair.startWorker()
    try await pair.until { try await pair.job(job).attempts.first?.state == .failed }
    #expect(try await pair.job(job).attempts.first?.endReason == .infrastructureFailure)
    // The retry waits out its back-off on the coordinator's clock.
    pair.fleet.clock.advance(by: 2)
    try await pair.until { try await pair.state(job) == .succeeded }
    #expect(try await pair.job(job).attempts.map(\.number) == [1, 2])
    #expect(try await pair.result(job).attempt == 2)
    #expect(
      try await pair.events().contains {
        $0.reference?.attempt == 1 && $0.event == .finished && $0.reason == "worker_restarted"
      })
  }
}

/// A job its submitter's grant does not cover is queued by the coordinator, which checks only who may submit at
/// all, and refused by the worker; the coordinator does not offer it to that node again, even once a roster
/// widens the grant.
@Test(.timeLimit(.minutes(1))) func aSpecOutsideTheSubmittersScopeIsRefusedAndTheNodeExcluded() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 5, by: Fleet.agent)
    try await pair.until { try await pair.events().contains { $0.event == .refused } }
    #expect(pair.workerLog.entries("offer_refused").first?.metadata["reason"] == "out_of_scope")
    // The narrowed binding covers reading only build jobs too.
    try await pair.publishNext { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.agent {
        document.identities[index].bindings = [RoleBinding(role: "agent", scope: nil, expires: nil)]
      }
    }
    try await pair.until { await pair.engine?.heldRosterVersion == 3 }
    // The refusal reaches the coordinator as the attempt's result, which may still be on its way.
    try await pair.until { try await pair.job(job, of: Fleet.agent).attempts.map(\.state) == [.refused] }
    for _ in 0..<3 { try await pair.round() }
    let after = try await pair.job(job, of: Fleet.agent)
    #expect(after.state == .queued)
    #expect(after.attempts.map(\.state) == [.refused])
    #expect(pair.workerLog.entries("offer_refused").count == 1)
  }
}

/// A job naming a tier whose ceremony is `touch` needs its submitter's presence signature; with it, the worker
/// still refuses, since it holds no leases for any tier.
@Test(.timeLimit(.minutes(1))) func aTouchTierNeedsPresenceAndThenLeases() async throws {
  try await EndToEnd.scenario { pair in
    let untouched = try await pair.submit(runSeconds: 5, tiers: ["guarded"])
    try await pair.until { try await pair.job(untouched).attempts.first?.state == .refused }
    let touched = try await pair.submit(runSeconds: 5, tiers: ["guarded"], touched: true)
    try await pair.until { try await pair.job(touched).attempts.first?.state == .refused }
    let reasons = try await pair.events().filter { $0.event == .refused }.map {
      [$0.reference?.jobID ?? "", $0.reason]
    }
    #expect(reasons == [[untouched, "presence_required"], [touched, "leases_unavailable"]])
  }
}

/// A roster that suspends a running job's submitter reaches the worker with a heartbeat reply; the worker stops
/// the job and reports it canceled.
@Test(.timeLimit(.minutes(1))) func aRosterSuspendingTheSubmitterStopsItsRunningJob() async throws {
  try await EndToEnd.scenario { pair in
    let job = try await pair.submit(runSeconds: 86_400)
    try await pair.until { try await pair.isRunning(job) }
    func setLaptop(_ status: IdentityStatus) -> (inout RosterDocument) -> Void {
      { document in
        for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
          document.identities[index].status = status
        }
      }
    }
    try await pair.publishNext(setLaptop(.suspended))
    try await pair.until {
      let version = await pair.engine?.heldRosterVersion
      return try await pair.phase(job) == .reported && version == 3
    }
    #expect(
      try await pair.events().contains { $0.event == .finished && $0.reason == "submitter_not_active" })
    // Reinstated, the submitter can read what the coordinator recorded.
    try await pair.publishNext(setLaptop(.active))
    #expect(try await pair.state(job) == .canceled)
    #expect(
      try await pair.result(job)
        == ResultBody(jobID: job, attempt: 1, outcome: .canceled, reason: "submitter_not_active"))
  }
}

/// Two nodes hold prekeys. A job sealed to the other node alone is never offered to this worker, however often it
/// claims, and goes to its recipient; one sealed to this worker alone runs here.
@Test(.timeLimit(.minutes(1))) func aSealedJobIsOfferedOnlyToItsRecipient() async throws {
  try await EndToEnd.scenario { pair in
    let fleet = pair.fleet
    #expect(
      try await pair.sendInSession("PUT", "/prekeys", fleet.publishedPrekey(for: Fleet.otherMac)) == 200)
    try await pair.until { try await pair.directory(by: Fleet.laptop).prekeys.count == 2 }
    #expect(try await pair.directory(by: Fleet.laptop).prekeys.map(\.node) == [Fleet.mac, Fleet.otherMac])
    let elsewhere = try await pair.submit(runSeconds: 5, onlyTo: [Fleet.otherMac])
    for _ in 0..<3 { try await pair.round() }
    #expect(try await pair.state(elsewhere) == .queued)
    #expect(
      try await pair.sendInSession("POST", "/nodes/heartbeat", fleet.heartbeat(by: Fleet.otherMac)) == 200)
    await pair.queue?.completeClockExchange(of: Fleet.otherMac, agreeingWith: fleet.clock)
    #expect(try await pair.sendInSession("POST", "/attempts/claim", fleet.claim(by: Fleet.otherMac)) == 200)
    #expect(try await pair.job(elsewhere).attempts.map(\.nodeID) == [Fleet.otherMac])
    let here = try await pair.submit(runSeconds: 5, onlyTo: [Fleet.mac])
    try await pair.until { try await pair.state(here) == .succeeded }
    #expect(try await pair.job(here).attempts.map(\.nodeID) == [Fleet.mac])
    #expect(pair.workerLog.entries("offer_admitted").count == 1)
  }
}

/// A coordinator restored to a snapshot taken before the worker published its prekey holds none; the worker sees
/// that in its next heartbeat reply, publishes the same prekey again, and sealed jobs run.
@Test(.timeLimit(.minutes(1))) func aRestoredCoordinatorIsGivenThePrekeyAgain() async throws {
  let pair = try await EndToEnd()
  do {
    try await pair.startCoordinator()
    for roster in pair.rosters { try await pair.publish(roster) }
    await pair.stopCoordinator()
    let snapshot = try await pair.snapshotCoordinator()
    try await pair.startCoordinator()
    try await pair.startWorker()
    try await pair.until { try await !pair.directory(by: Fleet.laptop).prekeys.isEmpty }
    let published = try await pair.directory(by: Fleet.laptop).prekeys.map(\.prekeyID)
    await pair.stopCoordinator()
    try await pair.restoreCoordinator(to: snapshot)
    try await pair.startCoordinator()
    try await pair.until { pair.workerLog.entries("prekey_published").count == 2 }
    #expect(try await pair.directory(by: Fleet.laptop).prekeys.map(\.prekeyID) == published)
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
  } catch {
    await pair.stop()
    throw error
  }
  await pair.stop()
}

/// The operator's side of an enrollment, as the authority does it over HTTP: waits for the device's request, takes it
/// in, compares the words the device shows, and publishes the roster that adds the node, its checkpoint and the
/// response. Meanwhile, each time the worker sleeps, it moves the worker's clock on by one poll, so the worker takes
/// one step, until `enrolled` is set. Answers the new roster.
private func approveEnrollment(
  _ authority: EnrollmentAuthority, chain: [VerifiedRoster], base: URL, workerDirectory: String,
  workerClock: ManualSleepClock, enrolled: Flag
) async throws -> VerifiedRoster {
  struct Pending: Decodable {
    let requests: [Data]
  }
  func stepping(until condition: () async throws -> Bool) async throws {
    try await eventually {
      if try await condition() { return true }
      if workerClock.sleeperCount > 0 { workerClock.advance(by: WorkerEnrollment.pollInterval) }
      return false
    }
  }
  var envelopes: [Data] = []
  try await stepping {
    let request = try authority.pendingRequest(current: chain[chain.count - 1])
    let (status, body) = try await httpExchange(base, "POST", "/enrollment/requests/pending", request)
    #expect(status == 200)
    envelopes = try JSONDecoder().decode(Pending.self, from: body).requests
    return !envelopes.isEmpty
  }
  let pending = try authority.receive(try #require(envelopes.first), chain: chain)
  // The words the device shows, as `cerebryte-worker enroll` prints them, once the worker has noted that the
  // coordinator holds the request. Each look is made at once, never waiting on a clock.
  var shown: HandoffOutcome?
  try await stepping {
    shown = await EnrollmentFiles(stateDirectory: workerDirectory).awaitRequest(
      within: .zero, polling: .zero, clock: ManualSleepClock())
    if case .sent = shown { return true }
    return false
  }
  guard case .sent(let requestID, let fingerprint) = shown else { throw NoWordsShown() }
  #expect(requestID == pending.requestID)
  #expect(pending.fingerprint.words == Array(fingerprint.words.prefix(6)))
  let approval = try authority.approve(
    pending.requestID, typedWords: fingerprint.typedWords.joined(separator: " "), grant: pending.grant,
    chain: chain)
  let id = pending.requestID.uuidString.lowercased()
  #expect(try await httpExchange(base, "PUT", "/roster", approval.roster.encoded).status == 200)
  #expect(try await httpExchange(base, "PUT", "/roster/checkpoint", approval.checkpoint).status == 200)
  #expect(
    try await httpExchange(base, "PUT", "/enrollment/requests/\(id)/response", approval.response).status
      == 200)
  try await stepping { enrolled.isSet }
  return approval.roster
}

/// A worker started on an empty state directory waits for a bundle, enrolls through the coordinator over HTTP once
/// the operator approves, adopts the roster that lists it, publishes its prekey, and runs a job sealed to it.
@Test(.timeLimit(.minutes(1))) func aWorkerEnrollsAndRunsASealedJobOverHTTP() async throws {
  let pair = try await EndToEnd(enrolling: true)
  do {
    try await pair.startCoordinator()
    for roster in pair.rosters { try await pair.publish(roster) }
    let authority = try EnrollmentAuthority(
      trust: pair.fleet.fleetTrust, signer: pair.fleet.enrollmentSigner, clock: pair.fleet.clock)
    let prekey = try authority.publishPrekey(
      try PrekeyPrivateKey(), current: pair.rosters[pair.rosters.count - 1])
    #expect(try await pair.send("PUT", "/enrollment/authority", prekey) == 200)
    let bundle = try authority.issue(
      EnrollmentScene.nodeGrant(id: pair.node), addressHint: pair.address.url.absoluteString,
      chain: pair.rosters)
    let tokenID = bundle.token.id.uuidString.lowercased()
    #expect(
      try await pair.send(
        "PUT", "/enrollment/tokens/\(tokenID)",
        authority.announce(bundle.token.id, current: pair.rosters[pair.rosters.count - 1])) == 200)
    try EnrollmentFiles(stateDirectory: pair.workerDirectory.path).handOff(
      EnrollmentHandoff(
        bundle: bundle.line, nodeID: pair.node, keyStorage: .software, confirmedAtConsole: false))

    let enrolled = Flag()
    let operatorSide = Task {
      [
        chain = pair.rosters, base = pair.address.url, directory = pair.workerDirectory.path,
        clock = pair.workerClock
      ] in
      try await approveEnrollment(
        authority, chain: chain, base: base, workerDirectory: directory, workerClock: clock,
        enrolled: enrolled)
    }
    try await pair.startWorker()
    enrolled.set()
    pair.adopt(try await operatorSide.value)
    #expect(pair.workerLog.entries("enrollment_completed").first?.metadata["node_id"] == "\(pair.node)")
    #expect(!pair.workerLog.entries("roster_adopted").isEmpty)
    #expect(
      try Data(contentsOf: URL(fileURLWithPath: FleetTrustFile.path(in: pair.workerDirectory.path)))
        == Data(contentsOf: URL(fileURLWithPath: FleetTrustFile.path(in: pair.coordinatorDirectory.path))))
    try await pair.until { await pair.engine?.heldRosterVersion == 3 }

    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    #expect(try await pair.job(job).attempts.map(\.nodeID) == [pair.node])
    #expect(!pair.workerLog.entries("prekey_published").isEmpty)
    try await pair.answerRecorded(job)
  } catch {
    await pair.stop()
    throw error
  }
  await pair.stop()
}

// MARK: Sessions

/// The worker's heartbeats, starts, results, prekeys and metrics reports travel only inside its control session, and
/// its claims only inside its claim session, each answered there: nothing goes outside them. Each session's
/// operations are the responder hint, one handshake and the frames, and the control session's the directory too.
@Test(.timeLimit(.minutes(1))) func aWorkersRequestsTravelOnlyInsideItsTwoSessions() async throws {
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    try await pair.until { pair.queue?.nodeReports().contains { $0.nodeID == Fleet.mac } == true }
    try await pair.idle(running: false)
    let answers = try #require(pair.answers)
    for operation in ["heartbeat", "claim", "start", "result", "prekey", "metrics"] {
      #expect(
        answers.answers(to: operation).contains { $0 != .unreachable && $0 != .notSent }, "\(operation)")
    }
    let (control, claims) = (try #require(pair.path), try #require(pair.claimPath))
    let handshake: Set = ["getSessionResponder", "openSession", "exchangeSessionFrame"]
    #expect(Set(control.operations) == handshake.union(["readDirectory"]))
    #expect(Set(claims.operations).isSuperset(of: handshake))
    #expect(Set(claims.operations).isSubset(of: handshake.union(["readDirectory"])))
    for path in [control, claims] { #expect(path.operations.filter { $0 == "openSession" }.count == 1) }
    // Every answer the engine was given came from a request frame on its session's path.
    let carried = answers.answers.filter { ![CoordinatorAnswer.notSent, .heldBack].contains($0.answer) }
    let claimed = carried.filter { $0.operation == "claim" }.count
    #expect(claims.requestFrames == claimed)
    #expect(control.requestFrames == carried.count - claimed)
    for session in ["control", "claim"] {
      #expect(
        try pair.counted("worker_sessions_opened_total", ["session": session, "result": "opened"]) == 1)
      #expect(try pair.counted("worker_session_reopens_total", ["session": session]) == 0)
    }
    #expect(try pair.counted("worker_session_reopens_total") == 0)
  }
}

/// A claim held up on its way, as one waiting for work is, delays nothing else the worker sends: the job it took
/// before runs and its result is reported and answered in the control session while the claim waits.
@Test(.timeLimit(.minutes(1))) func aResultIsNotDelayedByAClaimThatWaits() async throws {
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let claims = try #require(pair.claimPath)
    let job = try await pair.submit(runSeconds: 600)
    try await pair.until { try await pair.isRunning(job) }
    claims.interfere(.hold, frames: 1)
    try await pair.until { claims.held == 1 }
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(claims.held == 1)
    #expect(try #require(pair.answers).answers(to: "result") == [.accepted])
    claims.release()
  }
}

/// A worker that holds no roster checkpointed within its bound catches up through the signed directory before its
/// first handshake, and counts what it adopts there under source `directory`: the roster that lists the coordinator
/// comes from no heartbeat's reply.
@Test(.timeLimit(.minutes(1))) func aWorkerCatchesItsRosterUpThroughTheDirectoryBeforeItsFirstHandshake()
  async throws
{
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    try await pair.until { path.operations.contains("openSession") }
    let operations = path.operations
    let read = try #require(operations.firstIndex(of: "readDirectory"))
    let hello = try #require(operations.firstIndex(of: "openSession"))
    #expect(read < hello)
    let adopted = pair.workerLog.entries("roster_adopted").filter {
      $0.metadata["version"]?.description == "2"
    }
    #expect(adopted.map { $0.metadata["source"]?.description } == ["directory"])
  }
}

/// How a session ends when the coordinator restarts under it: `session_unknown`, or `unreachable` when a request the
/// worker sends in the background, such as a report, leaves while the coordinator is down. The restart test pins the
/// first; the tests of a stale roster only need the session to have ended.
private let restartEnds: Set<String> = ["session_unknown", "unreachable"]

/// A worker whose roster goes past the bound with its session open keeps that session: its heartbeats and its
/// result travel and are answered in it, it ends nothing as `client_roster_stale`, and it claims nothing. It raises
/// `roster_stale`.
@Test(.timeLimit(.minutes(1))) func aStaleRosterKeepsTheOpenSessionAndClaimsNothing() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let (answers, claimPath) = (try #require(pair.answers), try #require(pair.claimPath))
    let job = try await pair.submit(runSeconds: 60)
    try await pair.until { try await pair.isRunning(job) }
    try await pair.goStale(running: true)
    let claims = claimPath.requestFrames
    let heartbeats = answers.answers(to: "heartbeat").count
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    // A claim sent before the roster went stale waits out its wait at the coordinator: once it is answered, the
    // claim loop sleeps, and each round wakes it, to claim nothing: it does not even try.
    try await pair.idle(running: false)
    let claimsTried = answers.answers(to: "claim").count
    for _ in 0..<5 {
      try await pair.round()
      try await pair.idle(running: false)
    }
    #expect(claimPath.requestFrames == claims)
    #expect(answers.answers(to: "claim").count == claimsTried)
    #expect(answers.answers(to: "result") == [.accepted])
    let since = answers.answers(to: "heartbeat").dropFirst(heartbeats)
    #expect(since.count >= 5)
    #expect(since.allSatisfy { if case .heartbeat = $0 { true } else { false } }, "\(since)")
    #expect(path.operations.filter { $0 == "openSession" }.count == 1)
    #expect(pair.closedReasons().isEmpty)
    #expect(!pair.workerLog.entries("roster_stale").isEmpty)
  }
}

/// A port something else holds when the coordinator restarts on it, as another process may have taken it since it
/// was freed, is waited for: the coordinator serves once the holder lets go.
@Test(.timeLimit(.minutes(1))) func aRestartWaitsOutAHolderOfItsPort() async throws {
  try await EndToEnd.scenario { pair in
    await pair.stopCoordinator()
    let held = try await holdLoopbackPort(onceFree: pair.port)
    let release = Task {
      try await Task.sleep(for: .milliseconds(300))
      close(held)
    }
    try await pair.startCoordinator()
    try await release.value
    try await pair.until { await pair.engine?.heldRosterVersion == pair.rosterVersion }
  }
}

/// A listener the stopped coordinator closed, kept open by a program being started until its exec closes it, is
/// waited out by the restart: here a second descriptor of it, closed a moment after the stop, stands for that program.
@Test(.timeLimit(.minutes(1))) func aRestartWaitsOutItsListenerKeptOpenByAProgramBeingStarted() async throws {
  try await EndToEnd.scenario { pair in
    let closed = try await pair.stopCoordinatorKeepingItsListenerOpen()
    try await pair.startCoordinator()
    #expect(closed.isSet)
    try await pair.until { await pair.engine?.heldRosterVersion == pair.rosterVersion }
  }
}

/// A port held for a restart test is taken once the stopped coordinator's listener, kept open as above, is closed.
@Test(.timeLimit(.minutes(1))) func aHoldOfTheStoppedCoordinatorsPortWaitsOutItsListener() async throws {
  try await EndToEnd.scenario { pair in
    let closed = try await pair.stopCoordinatorKeepingItsListenerOpen()
    close(try await holdLoopbackPort(onceFree: pair.port))
    #expect(closed.isSet)
    try await pair.startCoordinator()
    try await pair.until { await pair.engine?.heldRosterVersion == pair.rosterVersion }
  }
}

/// Once the session a worker kept past the bound ends, here as the coordinator restarts, no other opens: every
/// request that needs one is answered as held back, and the directory is asked at most once a heartbeat interval.
/// That the heartbeats held back raise no `coordinator_unreachable` is in HealthTests, on clocks moved by hand.
@Test(.timeLimit(.minutes(1))) func aSessionEndedWithTheRosterStaleIsNotReopened() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let answers = try #require(pair.answers)
    try await pair.goStale()
    // A heartbeat in the open session asks the directory, once, for a roster that is fresh.
    try await pair.round()
    try await pair.restartCoordinator()
    let reads = { path.operations.filter { $0 == "readDirectory" }.count }
    let heartbeats = answers.answers(to: "heartbeat").count
    // Each round is a heartbeat interval and a second: the directory is asked once a round at most, however often
    // the heartbeats held back are tried again (the precise bound is in SessionTransportTests).
    let readBefore = reads()
    for _ in 0..<8 { try await pair.round() }
    #expect((1...8).contains(reads() - readBefore), "\(reads() - readBefore)")
    let since = answers.answers(to: "heartbeat").dropFirst(heartbeats)
    // The frame the restarted coordinator answers `session_unknown` is a heartbeat's, or a report's that went first,
    // whose directory read may have come while the coordinator was down.
    #expect(since.count >= 3)
    #expect(since.dropFirst().allSatisfy { $0 == .heldBack }, "\(since)")
    #expect([.unreachable, .notSent, .heldBack].contains(since.first), "\(since)")
    #expect(path.operations.filter { $0 == "openSession" }.count == 1)
    #expect(try pair.counted("worker_sessions_opened_total", ["result": "roster_stale"]) >= 2)
    let closed = pair.closedReasons()
    #expect(closed.count == 1 && closed.allSatisfy(restartEnds.contains), "\(closed)")
    #expect(try pair.reopenReasons().isEmpty)
    #expect(!pair.workerLog.entries("roster_stale").isEmpty)
  }
}

/// A session the worker kept past the bound that grows too old while the directory cannot be reached ends as aged,
/// and what it kept from leaving is not sent, not held back: the worker cannot tell the roster is all that stops it,
/// so it raises `coordinator_unreachable`. The session is kept for the shortest maximum age, 300 s, so its heartbeats
/// are answered up to its end and the outage is the one after it.
@Test(.timeLimit(.minutes(1))) func aSessionAgedWhileTheDirectoryIsUnreachableRaisesTheOutage() async throws {
  let path = SessionPath()
  let limits = try WorkerLimits(staleRosterSessionMaximumAgeSeconds: 300)
  try await EndToEnd.scenario(through: path, limits: limits) { pair in
    let answers = try #require(pair.answers)
    try await pair.goStale()
    path.refuseDirectory()
    let before = answers.answers.count
    try await pair.untilIdle { !pair.closedReasons().isEmpty }
    try await pair.untilIdle { !pair.workerLog.entries("coordinator_unreachable").isEmpty }
    let closed = pair.closedReasons()
    #expect(closed == ["client_session_aged"])
    // A claim made just before the roster went stale is held back in its own session, which is kept for no age.
    let since = answers.answers.dropFirst(before).filter { $0.operation != "claim" }.map(\.answer)
    #expect(since.contains { if case .heartbeat = $0 { true } else { false } }, "\(since)")
    #expect(since.contains(.notSent), "\(since)")
    #expect(!since.contains(.heldBack), "\(since)")
    #expect(path.operations.filter { $0 == "openSession" }.count == 1)
  }
}

/// One session failing again and again while the other answers is one outage: its first failure warns, and no answer
/// in the other session ends it.
@Test(.timeLimit(.minutes(1))) func aSessionFailingWhileTheOtherAnswersWarnsOnce() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let claimPath = try #require(pair.claimPath)
    try await pair.idle(running: false)
    claimPath.interfere(.refuse)
    try await pair.until { claimPath.interfered >= 4 }
    try await pair.round()
    #expect(refusals(of: pair).count >= 4)
    #expect(refusals(of: pair).filter { $0.level == .warning }.count == 1)
  }
}

/// Each session has its outage: both failing warn once each, and one answering again ends its own outage only, so
/// the other's failures stay quiet while its next failure warns again.
@Test(.timeLimit(.minutes(1))) func eachSessionWarnsOnceForItsOwnOutage() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let (answers, claimPath) = (try #require(pair.answers), try #require(pair.claimPath))
    // The coordinator's request budgets refill with its clock: the retries of both sessions must not spend them.
    func until(_ condition: () -> Bool) async throws {
      try await pair.until {
        pair.fleet.clock.advance(by: 2)
        return condition()
      }
    }
    func warnings() -> Int { refusals(of: pair).filter { $0.level == .warning }.count }
    try await pair.idle(running: false)
    claimPath.interfere(.refuse)
    answers.interfere(.refuse, withNext: "heartbeat")
    try await until { warnings() == 2 }
    // A refusal takes the next frame of the control session, whichever request it is: the heartbeats after it are
    // answered, which ends that session's outage.
    let refused = answers.answers(to: "heartbeat").count
    try await until {
      let heartbeats = answers.answers(to: "heartbeat")
      guard heartbeats.count >= refused + 2, case .heartbeat? = heartbeats.last else { return false }
      return true
    }
    let failures = claimPath.interfered
    try await until { claimPath.interfered > failures }
    #expect(warnings() == 2)
    // Refused again until one finds the control session answered, which is when a refusal warns.
    try await until {
      if warnings() == 3 { return true }
      answers.interfere(.refuse, withNext: "heartbeat")
      return false
    }
    #expect(warnings() == 3)
  }
}

/// The failures logged for a request refused before it left: those a refusal injected on a path causes, not those of
/// a connection the coordinator's own session handling ended.
private func refusals(
  of pair: EndToEnd
) -> [(level: Logger.Level, message: String, metadata: Logger.Metadata)] {
  pair.workerLog.entries("coordinator_request_failed").filter {
    $0.metadata["error"] == "coordinator_unreachable"
  }
}

/// A session the worker kept past the bound ends at the worker's own maximum age for it, by its monotonic clock, with
/// the coordinator's wall clock standing still as one that keeps no maximum age of its own: it ends as
/// `client_session_aged`, and no other opens. The worker's bound, 300 s, is under the 43,200 s the coordinator states,
/// so the worker's own bound ends the session, not the coordinator's word.
@Test(.timeLimit(.minutes(1))) func aSessionKeptPastTheBoundEndsAtTheWorkersMaximumAge() async throws {
  let path = SessionPath()
  let limits = try WorkerLimits(staleRosterSessionMaximumAgeSeconds: 300)
  try await EndToEnd.scenario(through: path, limits: limits) { pair in
    let answers = try #require(pair.answers)
    try await pair.goStale()
    try await pair.round()
    #expect(pair.closedReasons().isEmpty)
    pair.workerClock.advance(by: .seconds(limits.staleRosterSessionMaximumAgeSeconds))
    try await pair.untilIdle { !pair.closedReasons().isEmpty }
    let heartbeats = answers.answers(to: "heartbeat").count
    // Heartbeats held back are tried again on a growing back-off, so how many a round holds varies.
    try await pair.untilIdle { answers.answers(to: "heartbeat").count >= heartbeats + 2 }
    try await pair.round()
    let closed = pair.closedReasons()
    #expect(closed == ["client_session_aged"])
    let since = answers.answers(to: "heartbeat").dropFirst(heartbeats)
    #expect(since.allSatisfy { $0 == .heldBack }, "\(since)")
    #expect(path.operations.filter { $0 == "openSession" }.count == 1)
    #expect(try pair.reopenReasons().isEmpty)
  }
}

/// A coordinator that states a maximum age of 300 s has each of the worker's sessions closed by the worker once less
/// than 30 s of it is left, by the worker's own clock, and a new one opened before the next request: they reopen as
/// `expiring`, never after a frame refused for the session's age, and no request goes unanswered for it.
@Test(.timeLimit(.minutes(1))) func aSessionNearTheCoordinatorsStatedMaximumAgeIsReopenedFirst() async throws
{
  let path = SessionPath()
  var settings = SessionSettings()
  settings.maximumAgeSeconds = 300
  try await EndToEnd.scenario(through: path, sessionSettings: settings) { pair in
    let answers = try #require(pair.answers)
    try await pair.until {
      try pair.reopenReasons()["expiring"] != nil && pair.reopenReasons(of: .claim)["expiring"] != nil
    }
    try await pair.round()
    #expect(Set(try pair.reopenReasons().keys) == ["expiring"])
    #expect(Set(try pair.reopenReasons(of: .claim).keys) == ["expiring"])
    #expect(Set(pair.closedReasons()) == ["expiring"])
    #expect(!answers.answers.contains { $0.answer == .unreachable }, "\(answers.answers)")
    #expect(path.operations.filter { $0 == "openSession" }.count >= 2)
  }
}

/// The claim session reopens early enough that the longest claim wait fits in it, and the control session, whose
/// requests wait for no work, by its margin alone: with 300 s stated, a 5 s margin and a 55 s longest claim wait, and a
/// heartbeat and a claim each 50 s, the claim session is reopened 250 s after it opened, with 50 s left, and the control
/// session 300 s after.
@Test(.timeLimit(.minutes(1))) func theClaimSessionReopensEarlyEnoughForItsLongestClaimWait() async throws {
  let path = SessionPath()
  var settings = SessionSettings()
  settings.maximumAgeSeconds = 300
  let limits = try WorkerLimits(claimWaitMaximumSeconds: 55, sessionReopenMarginSeconds: 5)
  try await EndToEnd.scenario(through: path, limits: limits, sessionSettings: settings) { pair in
    let claimPath = try #require(pair.claimPath)
    try await pair.untilIdle { claimPath.operations.contains("openSession") }
    try await pair.idle(running: false)
    // The steps at which each session was reopened as expiring.
    var reopenedAt: [WorkerSessionLabel: [Int]] = [:]
    for step in 1...14 {
      pair.workerClock.advance(by: .seconds(50))
      try await pair.idle(running: false)
      for label in WorkerSessionLabel.allCases {
        let reopens = Int(try pair.reopenReasons(of: label)["expiring"] ?? 0)
        if reopens > reopenedAt[label, default: []].count { reopenedAt[label, default: []].append(step) }
      }
    }
    let gaps = { (label: WorkerSessionLabel) in
      let steps = reopenedAt[label, default: []]
      return zip(steps, steps.dropFirst()).map { $1 - $0 }
    }
    #expect(Set(gaps(.claim)) == [5], "\(reopenedAt)")
    #expect(Set(gaps(.control)) == [6], "\(reopenedAt)")
    #expect(Set(try pair.reopenReasons(of: .claim).keys) == ["expiring"])
    #expect(Set(try pair.reopenReasons().keys) == ["expiring"])
  }
}

/// How a `close` gets no answer.
enum LostClose: String, CaseIterable, Sendable {
  /// It never leaves: the connection is refused.
  case refused
  /// It reaches the coordinator, which ends the session, and its answer is lost as the connection closes.
  case answerLost

  var interference: SessionPath.Interference {
    switch self {
    case .refused: .refuse
    case .answerLost: .drop
    }
  }
}

/// A worker whose claim session's `close` gets no answer, as it reopens that session at its identity's least limit,
/// sends the close again before its hello: the coordinator has ended the old claim session, by the first close or by
/// the one sent again, which is answered `session_unknown` when the first got there, so the hello ends none of the
/// worker's sessions to make room, and its control session goes on. With 300 s stated, a 5 s margin and a 55 s longest
/// claim wait, the claim session reopens 250 s after it opened, ahead of the control session.
@Test(.timeLimit(.minutes(1)), arguments: LostClose.allCases)
func aClaimSessionsLostCloseIsSentAgainSoTheControlSessionIsKept(lost: LostClose) async throws {
  let path = SessionPath()
  var settings = SessionSettings()
  settings.maximumAgeSeconds = 300
  settings.perIdentity = 2
  let limits = try WorkerLimits(claimWaitMaximumSeconds: 55, sessionReopenMarginSeconds: 5)
  try await EndToEnd.scenario(through: path, limits: limits, sessionSettings: settings) { pair in
    let claimPath = try #require(pair.claimPath)
    try await pair.untilIdle { claimPath.operations.contains("openSession") }
    try await pair.idle(running: false)
    claimPath.interfereWithCloses(lost.interference, frames: 1)
    var steps = 0
    while try pair.reopenReasons(of: .claim).isEmpty, steps < 14 {
      pair.workerClock.advance(by: .seconds(50))
      try await pair.idle(running: false)
      steps += 1
    }
    #expect(try pair.reopenReasons(of: .claim) == ["expiring": 1])
    #expect(claimPath.closesInterfered == 1)
    #expect(pair.workerLog.entries("session_close_unconfirmed").isEmpty)
    let ended = pair.coordinatorLog.entries("session_closed")
      .filter { $0.metadata["peer"]?.description == pair.node }
      .compactMap { $0.metadata["reason"]?.description }
    #expect(Set(ended) == ["peer_closed"], "\(ended)")
    #expect(Set(try pair.reopenReasons().keys).isSubset(of: ["expiring"]))
  }
}

/// A checkpoint of the roster held, reaching the directory once the worker's session has ended past the bound, makes
/// the roster fresh again: the worker opens a new session and claims as before.
@Test(.timeLimit(.minutes(1))) func aFreshCheckpointReopensTheSessionAndClaimsResume() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let claimPath = try #require(pair.claimPath)
    try await pair.goStale()
    try await pair.round()
    try await pair.restartCoordinator()
    for _ in 0..<3 { try await pair.round() }
    let claims = claimPath.requestFrames
    try await pair.publishCheckpoint(of: pair.rosters[pair.rosters.count - 1])
    pair.fleet.clock.advance(by: TimeInterval(JobObjects.heartbeatInterval))
    try await pair.until { path.operations.filter { $0 == "openSession" }.count == 2 }
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(claimPath.requestFrames > claims)
    let reasons = try pair.reopenReasons()
    #expect(reasons.values.reduce(0, +) == 1 && reasons.keys.allSatisfy(restartEnds.contains), "\(reasons)")
    // The claim session reopens at most once, as the restart or the stale roster ended it: a claim the worker checked
    // under the fresh roster that reaches its session only once a heartbeat has adopted the stale one is held back,
    // and the session ends as `client_roster_stale` (docs/spec/worker.md, "Sessions").
    let claimReasons = try pair.reopenReasons(of: .claim)
    #expect(
      claimReasons.values.reduce(0, +) <= 1
        && claimReasons.keys.allSatisfy(restartEnds.union(["client_roster_stale"]).contains),
      "\(claimReasons)")
    #expect(try await pair.job(job).attempts.map(\.nodeID) == [pair.node])
  }
}

/// A party on the path that answers the worker's heartbeat frames with plain answers of its own, a heartbeat's reply
/// and a `session_unknown` refusal, each with the coordinator's times an hour ahead, changes nothing: no answer from
/// outside the session reaches the engine, so no clock is measured from one. Each ends its session and is reported as
/// no answer, and the next heartbeat opens a new session and is answered.
@Test(.timeLimit(.minutes(1))) func aForgedPlainAnswerOnThePathReachesNothing() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let answers = try #require(pair.answers)
    let ahead = wholeMilliseconds(pair.fleet.clock.now()) + 3_600_000
    let times = #"{"received_at_milliseconds":\#(ahead),"replied_at_milliseconds":\#(ahead)}"#
    let reply =
      #"{"attempts":[],"maximum_claim_wait_seconds":1,"rosters":[],"roster_version":2,"clock":\#(times)}"#
    let refusal = #"{"reason":"session_unknown","clock":\#(times)}"#
    let forgeries: [SessionPath.Interference] = [
      .forge(status: .ok, contentType: "application/json", body: Data(reply.utf8)),
      .forge(status: .unauthorized, contentType: "application/json", body: Data(refusal.utf8)),
    ]
    let samples = try pair.counted("clock_samples_total")
    for (index, forged) in forgeries.enumerated() {
      answers.interfere(forged, withNext: "heartbeat")
      try await pair.until { path.interfered == index + 1 }
      try await pair.quiescent(running: false)
    }
    try await pair.until { answers.answers(to: "heartbeat").last.map { $0 != .unreachable } ?? false }
    // The engine measures an answer once it is handed over, after it is recorded here. The sample is waited for
    // with no clock moved, so no heartbeat leaves that the worker would not send at once.
    do {
      try await eventually(timeout: .seconds(5)) { try pair.counted("clock_samples_total") > samples }
    } catch is ConditionNotReached {
      Issue.record(
        "no clock sample was counted in 5 s; the heartbeats' answers: \(answers.answers(to: "heartbeat"))")
    }
    let heartbeats = answers.answers(to: "heartbeat")
    #expect(!answers.answers.contains { ($0.answer.times?.receivedAt ?? 0) >= ahead })
    #expect(heartbeats.filter { $0 == .unreachable }.count == 2)
    let reopened = (
      unreachable: try pair.counted("worker_session_reopens_total", ["reason": "unreachable"]),
      unknown: try pair.counted("worker_session_reopens_total", ["reason": "session_unknown"])
    )
    #expect(reopened.unreachable == 1)
    #expect(reopened.unknown == 1)
  }
}

/// A coordinator restarted while a job runs has lost the worker's session: the worker's next frame, which the
/// restarted coordinator reads, is answered `session_unknown`, the worker opens a new session, and the job runs once
/// and succeeds.
@Test(.timeLimit(.minutes(1))) func aSessionTheCoordinatorLostIsReopenedAndTheJobRunsOnce() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let job = try await pair.submit(runSeconds: 60)
    try await pair.until { try await pair.isRunning(job) }
    try await pair.idle(running: true)
    await pair.stopCoordinator()
    try await pair.startCoordinator()
    // A frame sent on a connection kept open to the stopped coordinator fails before the restarted one reads it,
    // which ends the session as `unreachable`: that end is shown on its own below.
    path.reconnect()
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(try pair.reopenReasons() == ["session_unknown": 1])
    #expect(path.operations.filter { $0 == "openSession" }.count == 2)
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

/// A connection that closes while a frame is exchanged, as one kept open to a stopped coordinator does, leaves the
/// worker not knowing whether the frame was read: the request is reported as no answer and ends the session as
/// `unreachable`, the worker opens one new session, and the job runs once and succeeds.
@Test(.timeLimit(.minutes(1))) func aConnectionClosedMidExchangeReopensTheSessionOnce() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let answers = try #require(pair.answers)
    let job = try await pair.submit(runSeconds: 60)
    try await pair.until { try await pair.isRunning(job) }
    try await pair.idle(running: true)
    answers.interfere(.drop, withNext: "heartbeat")
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(path.interfered == 1)
    #expect(answers.answers(to: "heartbeat").filter { $0 == .unreachable }.count == 1)
    #expect(try pair.reopenReasons() == ["unreachable": 1])
    #expect(path.operations.filter { $0 == "openSession" }.count == 2)
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

/// A start whose answer is lost on the path, after the coordinator took it, is reported as no answer and ends its
/// session: the worker sends the same start in a new session, and the coordinator answers the repeat, unless a
/// heartbeat's reply says `started` first. Either way the job runs once.
@Test(.timeLimit(.minutes(1))) func aStartWhoseAnswerIsLostRunsTheJobOnce() async throws {
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let answers = try #require(pair.answers)
    answers.interfere(.drop, withNext: "start")
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    // A heartbeat that lists the attempt `started` may settle it first: then the start is not sent again, unless it
    // already was, and the coordinator acknowledges that repeat too.
    let told = try await pair.events().filter {
      $0.event == .toldStarted && $0.reference == AttemptReference(jobID: job, attempt: 1)
    }
    #expect(told.count == 1)
    let byHeartbeat = told.first?.reason == "heartbeat_started"
    let starts = answers.answers(to: "start")
    #expect(starts == [.unreachable, .accepted] || (byHeartbeat && starts == [.unreachable]), "\(starts)")
    #expect(try pair.counted("worker_session_reopens_total", ["reason": "unreachable"]) == 1)
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

/// A result whose answer is lost on the path, after the coordinator took it, is reported as no answer: the worker
/// sends the same result in a new session, and the coordinator answers the repeat as it answered the first.
@Test(.timeLimit(.minutes(1))) func aResultWhoseAnswerIsLostIsTakenOnce() async throws {
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let answers = try #require(pair.answers)
    answers.interfere(.drop, withNext: "result")
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    // The worker heard nothing back, so it sends the result again once its back-off is over.
    try await pair.until { try await pair.phase(job) == .reported }
    #expect(answers.answers(to: "result") == [.unreachable, .accepted])
    #expect(try await pair.events(.finished, of: job) == 1)
    #expect(try await pair.events(.reported, of: job) == 1)
    #expect(try await pair.result(job).attempt == 1)
  }
}

/// A request frame the path never lets leave, its connection refused, is reported as never sent, and the heartbeat
/// is signed again and answered.
@Test(.timeLimit(.minutes(1))) func aFrameThatNeverLeftIsReportedNotSent() async throws {
  let path = SessionPath()
  try await EndToEnd.scenario(through: path) { pair in
    let answers = try #require(pair.answers)
    let before = answers.answers(to: "heartbeat").count
    answers.interfere(.refuse, withNext: "heartbeat")
    try await pair.until { path.interfered == 1 }
    try await pair.until { answers.answers(to: "heartbeat").last.map { $0 != .notSent } ?? false }
    let after = Array(answers.answers(to: "heartbeat").dropFirst(before))
    #expect(after.first == .notSent)
    #expect(!after.contains(.unreachable))
  }
}

// MARK: The claim session

/// A worker whose roster is past the bound from its start, the directory holding none fresher, opens no claim session
/// and sends no claim, however long it runs: no heartbeat of its is answered, so it has no claim wait to claim with.
/// Once a checkpoint makes its roster fresh, it opens one and claims.
@Test(.timeLimit(.minutes(1))) func aWorkerWithAStaleRosterOpensNoClaimSessionUntilItIsFresh() async throws {
  let pair = try await EndToEnd(through: SessionPath())
  do {
    try await pair.startCoordinator()
    for roster in pair.rosters { try await pair.publish(roster) }
    try await pair.publishNext(checkpointed: false) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.agent {
        document.identities[index].bindings = [RoleBinding(role: "agent", scope: nil, expires: nil)]
      }
    }
    try await pair.startWorker()
    let (answers, control, claims) = (
      try #require(pair.answers), try #require(pair.path), try #require(pair.claimPath)
    )
    try await pair.until { await pair.engine?.heldRosterVersion == pair.rosterVersion }
    for _ in 0..<5 { try await pair.round() }
    #expect(claims.operations.isEmpty, "\(claims.operations)")
    #expect(answers.answers(to: "claim").isEmpty)
    #expect(control.operations.contains("readDirectory"))
    #expect(!control.operations.contains("openSession"))
    #expect(answers.answers(to: "heartbeat").allSatisfy { $0 == .heldBack })
    #expect(!pair.workerLog.entries("roster_stale").isEmpty)

    try await pair.publishCheckpoint(of: pair.rosters[pair.rosters.count - 1])
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(claims.operations.filter { $0 == "openSession" }.count == 1)
    #expect(try await pair.job(job).attempts.map(\.nodeID) == [pair.node])
  } catch {
    await pair.stop()
    throw error
  }
  await pair.stop()
}

/// A claim made as the roster goes past the bound, before the claim loop can see it has, is held back: no claim frame
/// leaves, and the claim session, which is kept past the bound for no age, ends as `client_roster_stale`.
@Test(.timeLimit(.minutes(1))) func aClaimMadeAsTheRosterGoesStaleIsHeldBackAndEndsItsSession() async throws {
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let (answers, claims) = (try #require(pair.answers), try #require(pair.claimPath))
    try await pair.until {
      try pair.counted("worker_sessions_opened_total", ["session": "claim", "result": "opened"]) >= 1
    }
    try await pair.goStale()
    try await pair.idle(running: false)
    let frames = claims.requestFrames
    #expect(await answers.send(.claim(Data("claim".utf8))) == .heldBack)
    #expect(claims.requestFrames == frames)
    #expect(pair.closedReasons(of: .claim) == ["client_roster_stale"])
    #expect(pair.closedReasons().isEmpty)
  }
}

/// A claim whose answer, an offer, is lost on the path and replaced by a plain `session_unknown` refusal ends the
/// claim session with no answer: the worker opens a new claim session and sends the same claim again, which the
/// coordinator answers with the offer standing for it. The job runs once.
@Test(.timeLimit(.minutes(1))) func aClaimAnsweredSessionUnknownIsSentAgainAndGivenItsStandingOffer()
  async throws
{
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let (answers, claims) = (try #require(pair.answers), try #require(pair.claimPath))
    // The worker's prekey is in the directory, so submitting moves no clock: the next claim is sent once the job is
    // queued, and is offered it.
    try await pair.until {
      try await pair.directory(by: Fleet.laptop).prekeys.contains { $0.node == pair.node }
    }
    try await pair.idle(running: false)
    let refusal = Data(#"{"reason":"session_unknown"}"#.utf8)
    claims.interfere(.forge(status: .unauthorized, contentType: "application/json", body: refusal), frames: 1)
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(claims.interfered == 1)
    let claimed = answers.answers(to: "claim")
    let lost = try #require(claimed.firstIndex(of: .unreachable))
    guard claimed.indices.contains(lost + 1), case .offer(let offer) = claimed[lost + 1] else {
      Issue.record("the claim sent again was not given the standing offer: \(claimed)")
      return
    }
    #expect(offer.jobID == job)
    #expect(offer.attempt == 1)
    #expect(try pair.reopenReasons(of: .claim) == ["session_unknown": 1])
    #expect(claims.operations.filter { $0 == "openSession" }.count == 2)
    #expect(try pair.reopenReasons(of: .control).isEmpty)
    #expect(pair.workerLog.entries("offer_admitted").count == 1)
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

/// A claim whose connection closes while it waits for work is withdrawn at once, and the coordinator ends its session
/// as abandoned. The worker, with no answer, opens a new claim session and sends the same claim, which is refused as
/// replayed, since it was withdrawn and given nothing; it claims afresh, and a job submitted after runs once.
@Test(.timeLimit(.minutes(1))) func aClaimWhoseConnectionClosesWhileItWaitsIsWithdrawnAndNothingRunsTwice()
  async throws
{
  try await EndToEnd.scenario(through: SessionPath()) { pair in
    let (answers, claims, queue) = (
      try #require(pair.answers), try #require(pair.claimPath), try #require(pair.queue)
    )
    try await pair.idle(running: false)
    claims.interfere(.cut(when: { await queue.waitingClaims == 1 }), frames: 1)
    try await pair.until { claims.cuts == 1 }
    try await eventually { await queue.waitingClaims == 0 }
    try await eventually {
      pair.coordinatorLog.entries("session_closed").contains {
        $0.metadata["reason"]?.description == "exchange_abandoned"
      }
    }
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    let claimed = answers.answers(to: "claim")
    let lost = try #require(claimed.firstIndex(of: .unreachable))
    guard claimed.indices.contains(lost + 1), case .refused(let problem) = claimed[lost + 1] else {
      Issue.record("the claim sent again was not refused: \(claimed)")
      return
    }
    #expect(problem.reason == "replayed")
    #expect(try pair.reopenReasons(of: .claim) == ["unreachable": 1])
    #expect(claims.operations.filter { $0 == "openSession" }.count == 2)
    #expect(try pair.reopenReasons(of: .control).isEmpty)
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

/// A worker that reopens its control session while a claim waits in its claim session, at the least
/// `sessions_per_identity` and with the coordinator still holding the old control session, has the coordinator end
/// that stale control session, though its claim's frame came first: the claim is not withdrawn and never refused, and
/// it is offered the job submitted after. Claims wait up to 10 s here, so the reopen comes within the claim's wait.
@Test(.timeLimit(.minutes(1))) func aControlSessionReopenedAtTheLimitLeavesTheWaitingClaimAlone() async throws
{
  var settings = SessionSettings()
  settings.perIdentity = 2
  try await EndToEnd.scenario(through: SessionPath(), sessionSettings: settings, claimWaitSeconds: 10) {
    pair in
    let (answers, claims, queue) = (
      try #require(pair.answers), try #require(pair.claimPath), try #require(pair.queue)
    )
    // The worker's prekey is in the directory, so submitting moves no clock.
    try await pair.until {
      try await pair.directory(by: Fleet.laptop).prekeys.contains { $0.node == pair.node }
    }
    try await pair.until { await queue.waitingClaims == 1 }
    // Every loop but the claim's sleeps, and the claim alone is in flight.
    try await eventually {
      let waiting = await queue.waitingClaims
      return waiting == 1 && pair.workerClock.sleeperCount == 3 && answers.inFlight == 1
    }
    // The control session's last frame, the heartbeat whose answer is lost, comes after the claim's.
    pair.fleet.clock.advance(by: 1)
    answers.interfere(.drop, withNext: "heartbeat")
    try await pair.until { try pair.reopenReasons() == ["unreachable": 1] }
    // The worker's sessions the coordinator ended; the operator's own close as it is done.
    let ended = {
      pair.coordinatorLog.entries("session_closed").filter { $0.metadata["peer"]?.description == pair.node }
        .compactMap { $0.metadata["reason"]?.description }
    }
    try await eventually { ended() == ["evicted"] }
    let job = try await pair.submit(runSeconds: 5)
    try await pair.until { try await pair.state(job) == .succeeded }
    try await pair.answerRecorded(job)
    #expect(ended() == ["evicted"])
    #expect(pair.workerLog.entries("claim_refused").isEmpty)
    #expect(try pair.reopenReasons(of: .claim).isEmpty)
    #expect(claims.operations.filter { $0 == "openSession" }.count == 1)
    let claimed = answers.answers(to: "claim")
    #expect(!claimed.contains(.unreachable), "\(claimed)")
    #expect(
      claimed.contains {
        guard case .offer(let offer) = $0 else { return false }
        return offer.jobID == job
      }, "\(claimed)")
    #expect(try await pair.events(.executing, of: job) == 1)
    #expect(try await pair.job(job).attempts.map(\.number) == [1])
  }
}

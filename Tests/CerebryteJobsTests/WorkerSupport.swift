import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

/// The public placeholder tiers, one per ceremony level.
let placeholderTiers = [
  RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "guarded", ceremony: .touch),
  RosterTier(name: "restricted", ceremony: .template), RosterTier(name: "release", ceremony: .deploy),
]

let diagnosticSchedule = Schedule(
  jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 20),
  retrySafety: .idempotent,
  maxRuntimeSeconds: 60)

let diagnosticTask = JobTask.diagnostic(DiagnosticTask(runSeconds: 1, exitCode: 0))

extension Fleet {
  /// The fleet's next roster, with the placeholder tiers and `change` applied.
  func tieredRoster(_ change: (inout RosterDocument) -> Void = { _ in }) throws -> VerifiedRoster {
    try successor(of: roster) { document in
      document.tiers = placeholderTiers
      change(&document)
    }
  }

  /// A job spec by `signer`, with the laptop's presence signature when `touched`, its payload sealed to the
  /// standing prekeys of `recipients`.
  func spec(
    by signer: String = Fleet.laptop, schedule: Schedule = diagnosticSchedule,
    payload: JobPayload = JobPayload(task: diagnosticTask), sealedTo recipients: [String] = Fleet.nodes,
    touched: Bool = false, lifetime: Int64 = 3600, issuedAt: Int64? = nil, audience: String? = nil,
    fleetID: UUID = Fleet.fleetID, rosterVersion: UInt64 = 1,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try spec(
      by: signer, schedule: schedule,
      sealedPayload: sealed(
        try encode(payload), to: recipients, by: signer, uniqueID: uniqueID, fleetID: fleetID),
      touched: touched, lifetime: lifetime, issuedAt: issuedAt, audience: audience, fleetID: fleetID,
      rosterVersion: rosterVersion, uniqueID: uniqueID)
  }

  /// A job spec carrying `sealedPayload` as is: a box, or anything a hostile submitter puts there.
  func spec(
    by signer: String = Fleet.laptop, schedule: Schedule = diagnosticSchedule, sealedPayload: Data,
    touched: Bool = false, lifetime: Int64 = 3600, issuedAt: Int64? = nil, audience: String? = nil,
    fleetID: UUID = Fleet.fleetID, rosterVersion: UInt64 = 1,
    uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: sealedPayload)), by: signer,
      issuedAt: issuedAt, lifetime: lifetime, audience: audience, uniqueID: uniqueID, fleetID: fleetID,
      rosterVersion: rosterVersion, presenceKey: touched ? laptopPresenceKey : nil)
  }

  /// A worker on `node` under `roster`, with its own replay store.
  func worker(
    _ roster: VerifiedRoster, node: String = Fleet.mac, highestEpochSeen: UInt64 = 1,
    replayStore: any ReplayStore = InMemoryReplayStore()
  ) -> WorkerVerifier {
    WorkerVerifier(
      roster: roster, highestEpochSeen: highestEpochSeen, node: node, clock: clock, replayStore: replayStore)
  }

  /// Sets the condition of the grant of `permission` held through the built-in role `role`.
  static func condition(
    _ permission: String, of role: String, to condition: GrantCondition, in document: inout RosterDocument
  ) {
    for index in document.roles.indices where document.roles[index].name == role {
      for grant in document.roles[index].grants.indices
      where document.roles[index].grants[grant].permission == permission {
        document.roles[index].grants[grant].condition = condition
      }
    }
  }

  /// Replaces the grant of `permission` held through the built-in role `role`.
  static func scope(
    _ permission: String, of role: String, to scope: GrantScope, in document: inout RosterDocument
  ) {
    for index in document.roles.indices where document.roles[index].name == role {
      for grant in document.roles[index].grants.indices
      where document.roles[index].grants[grant].permission == permission {
        document.roles[index].grants[grant].scope = scope
      }
    }
  }
}

func jobID(of spec: Data) throws -> String { try SignedObject(parsing: spec).contentHash.lowercaseHex }

extension WorkerVerifier {
  /// The checks for attempt `attempt` of `spec`, offered under its own job id.
  /// The node holds its standing prekeys unless `privateKey` says otherwise.
  func admit(
    _ spec: Data, attempt: Int64 = 1, history: JobHistory = .none,
    privateKey: ((UUID) -> PrekeyPrivateKey?)? = nil
  ) throws -> AdmittedJob {
    let node = node
    return try admit(
      jobID: try jobID(of: spec), attempt: attempt, spec: spec, history: history,
      privateKey: privateKey ?? { Fleet.standingKey($0, of: node) })
  }

  /// An offer's checks, by a node holding its standing prekeys.
  func admit(jobID: String, attempt: Int64, spec: Data, history: JobHistory) throws -> AdmittedJob {
    let node = node
    return try admit(
      jobID: jobID, attempt: attempt, spec: spec, history: history,
      privateKey: { Fleet.standingKey($0, of: node) })
  }
}

/// Expects `body` to throw exactly `expected`.
func expectRefusal<T>(
  _ expected: WorkerRefusal, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
) {
  do {
    _ = try body()
    Issue.record("expected \(expected.reason), but it was accepted", sourceLocation: sourceLocation)
  } catch {
    #expect(error as? WorkerRefusal == expected, sourceLocation: sourceLocation)
  }
}

/// Expects `body` to throw exactly `expected`.
func expectCancelRefusal<T>(
  _ expected: CancelRefusal, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
) {
  do {
    _ = try body()
    Issue.record("expected \(expected.reason), but the cancel was obeyed", sourceLocation: sourceLocation)
  } catch {
    #expect(error as? CancelRefusal == expected, sourceLocation: sourceLocation)
  }
}

/// A replay store that always fails, as a broken disk would.
struct BrokenReplayStore: ReplayStore {
  struct Failure: Error {}
  func contains(_ key: ReplayKey, at now: Date) throws -> Bool { throw Failure() }
  func insert(_ key: ReplayKey, retainUntil: Date, at now: Date) throws -> Bool { throw Failure() }
}

/// A coordinator queue under `roster`, for offers made the way a real coordinator makes them.
struct Coordinator {
  let fleet: Fleet
  let queue: JobQueue

  init(_ fleet: Fleet, roster: VerifiedRoster) throws {
    self.fleet = fleet
    queue = JobQueue(
      database: try inMemoryCoordinatorDatabase(),
      roster: RosterHolder(
        fleet: fleet.fleetTrust, RosterHolder.Trust(roster: roster, highestEpochSeen: roster.document.epoch)),
      clock: fleet.clock, sleeper: ManualSleepClock(), metrics: .forTests())
  }

  /// Queues `spec`, then offers the next job to `node`.
  func offer(_ spec: Data, to node: String = Fleet.mac) async throws -> Offer {
    _ = try await queue.submit(spec)
    _ = try await queue.heartbeat(try fleet.heartbeat(by: node))
    await queue.completeClockExchange(of: node, agreeingWith: fleet.clock)
    guard case .offer(let offer) = try await queue.claim(try fleet.claim(by: node)) else {
      throw CoordinatorError.noOffer
    }
    return offer
  }

  enum CoordinatorError: Error { case noOffer }
}

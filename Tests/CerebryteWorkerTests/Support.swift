import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteWorker

/// What enrollment leaves of a node's identity, set up directly for tests that start from an enrolled worker: a
/// software node key in `stateDirectory`, pinned with `nodeID` in its database, `database` if it is open already.
@discardableResult
func pinNode(
  _ nodeID: String = Fleet.mac, in stateDirectory: String, database: Database? = nil,
  at now: Int64 = Fleet.start
) throws -> NodeIdentity {
  let database = try database ?? StateDatabase.open(WorkerDatabase.kind, in: stateDirectory, at: now)
  let key = try NodeKeyFile.create(at: NodeKeyFile.path(in: stateDirectory))
  try database.withConnection { try NodeIdentity.pin(nodeID, publicKey: key.publicKey, in: $0, at: now) }
  return NodeIdentity(nodeID: nodeID, signingKey: key)
}

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(level: Logger.Level, message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(level: Logger.Level, message: String, metadata: Logger.Metadata)] { entries.withLock { $0 } }

  /// The messages logged, in order.
  var messages: [String] { all.map(\.message) }

  /// The entries with this message.
  func entries(_ message: String) -> [(level: Logger.Level, message: String, metadata: Logger.Metadata)] {
    all.filter { $0.message == message }
  }

  /// Which of these words were logged, in a message or a metadata value; metadata keys are fixed names, so a word
  /// that is also a key (`source`) is not a leak.
  func logged(anyOf words: [String]) -> Set<String> {
    CapturedLog.found(words, in: all)
  }

  /// A word is found when a message or a value is that word, or holds it as a whole token: set off by anything
  /// but a letter, a digit or an underscore, so that `roster_version` holds no `version`.
  static func found(
    _ words: [String], in entries: [(level: Logger.Level, message: String, metadata: Logger.Metadata)]
  ) -> Set<String> {
    let wanted = Set(words)
    var found: Set<String> = []
    func scan(_ text: String) {
      found.formUnion(wanted.intersection([text]))
      let tokens = text.split { !($0.isLetter || $0.isNumber || $0 == "_") }
      found.formUnion(wanted.intersection(tokens.map(String.init)))
    }
    func scan(_ value: Logger.Metadata.Value) {
      switch value {
      case .string(let string): scan(string)
      case .stringConvertible(let convertible): scan(convertible.description)
      case .array(let values): values.forEach { scan($0) }
      case .dictionary(let values): values.values.forEach { scan($0) }
      }
    }
    for entry in entries {
      scan(entry.message)
      entry.metadata.values.forEach { scan($0) }
    }
    return found
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }

  /// A logger whose lines are captured here, each with the metadata set on the logger merged in: set on a copy, it
  /// stays with that copy.
  var logger: Logger { Logger(label: "test") { _ in Capturing(log: self) } }

  private struct Capturing: LogHandler {
    let log: CapturedLog
    var metadata: Logger.Metadata = [:]
    var logLevel: Logger.Level = .trace

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
      get { metadata[key] }
      set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
      let merged = metadata.merging(event.metadata ?? [:]) { $1 }
      log.entries.withLock { $0.append((event.level, event.message.description, merged)) }
    }
  }
}

/// The alerts a worker raised, in order.
final class CapturedAlerts: Sendable {
  private let alerts = Mutex<[WorkerAlert]>([])

  var all: [WorkerAlert] { alerts.withLock { $0 } }

  var sink: @Sendable (WorkerAlert) -> Void { { alert in self.alerts.withLock { $0.append(alert) } } }
}

extension Fleet {
  /// The worker identity of `node`, with the key this fleet's roster lists for it.
  func nodeIdentity(_ node: String = Fleet.mac) -> NodeIdentity {
    NodeIdentity(nodeID: node, signingKey: key(node))
  }
}

/// A coordinator a test answers by hand: each request waits until the test answers it. A request whose sender is
/// canceled is answered as unreachable.
final class ScriptedTransport: CoordinatorTransport {
  private struct Pending {
    let id: UUID
    let request: CoordinatorRequest
    let continuation: CheckedContinuation<CoordinatorAnswer, Never>
  }

  private let pending = Mutex<[Pending]>([])
  private let sentCount = Mutex(0)
  private let renewalCount = Mutex(0)
  private let turn = Mutex<(held: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))

  /// Every request sent so far.
  var sent: Int { sentCount.withLock { $0 } }

  /// How often the engine asked to renew its claim session.
  var renewals: Int { renewalCount.withLock { $0 } }

  func renewClaimSession() async { renewalCount.withLock { $0 += 1 } }

  /// Holds back each request made in its turn, before it is made, until ``passTurn()``: as a request waits in a
  /// session's turn behind another.
  func holdTurn() { turn.withLock { $0.held = true } }

  /// Lets every request held back be made, and holds back no more.
  func passTurn() {
    let waiting = turn.withLock { turn in
      defer { turn = (false, []) }
      return turn.waiting
    }
    for continuation in waiting { continuation.resume() }
  }

  /// Requests held back, waiting for their turn.
  var turnsWaiting: Int { turn.withLock { $0.waiting.count } }

  func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made) {
    await withCheckedContinuation { continuation in
      let waits = turn.withLock { turn in
        if turn.held { turn.waiting.append(continuation) }
        return turn.held
      }
      if !waits { continuation.resume() }
    }
    let (request, made) = try await make()
    return (await send(request), made)
  }

  func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    let id = UUID()
    sentCount.withLock { $0 += 1 }
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // Checked under the lock, so a cancellation that found nothing to resume is seen here.
        let canceled = pending.withLock { pending in
          if Task.isCancelled { return true }
          pending.append(Pending(id: id, request: request, continuation: continuation))
          return false
        }
        if canceled { continuation.resume(returning: .unreachable) }
      }
    } onCancel: {
      let canceled = pending.withLock { pending -> Pending? in
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return nil }
        return pending.remove(at: index)
      }
      canceled?.continuation.resume(returning: .unreachable)
    }
  }

  /// The oldest request not yet answered that `matches`, once one is sent.
  func next(where matches: @escaping (CoordinatorRequest) -> Bool = { _ in true }) async throws
    -> ScriptedRequest
  {
    var found: Pending?
    try await eventually {
      found = pending.withLock { pending in
        guard let index = pending.firstIndex(where: { matches($0.request) }) else { return nil }
        return pending.remove(at: index)
      }
      return found != nil
    }
    let request = try #require(found)
    return ScriptedRequest(request: request.request, continuation: request.continuation)
  }

  /// The oldest heartbeat not yet answered.
  func nextHeartbeat() async throws -> ScriptedRequest {
    try await next {
      if case .heartbeat = $0 { return true }
      return false
    }
  }

  /// Whether a request is waiting for an answer.
  var hasPending: Bool { pending.withLock { !$0.isEmpty } }

  func hasPending(where matches: (CoordinatorRequest) -> Bool) -> Bool {
    pending.withLock { $0.contains { matches($0.request) } }
  }
}

/// One request sent to a ``ScriptedTransport``; answer it exactly once.
struct ScriptedRequest {
  let request: CoordinatorRequest
  let continuation: CheckedContinuation<CoordinatorAnswer, Never>

  func answer(_ answer: CoordinatorAnswer) { continuation.resume(returning: answer) }

  var object: SignedObject {
    get throws { try SignedObject(parsing: request.object) }
  }

  func body<T: Decodable>(_ type: T.Type) throws -> T {
    try JSONDecoder().decode(T.self, from: try object.body)
  }
}

extension Fleet {
  /// A diagnostic job spec by the laptop, running `runSeconds` and reporting `exitCode`.
  func diagnosticSpec(
    runSeconds: Int64 = 5, exitCode: Int64 = 0, memoryBytes: Int64 = 1 << 30,
    retrySafety: RetrySafety = .idempotent, maxRuntimeSeconds: Int64 = 60, task: JobTask? = nil,
    jobClass: String = DiagnosticTask.jobClass, lifetime: Int64 = 3600, rosterVersion: UInt64 = 1,
    sealedTo recipients: [String] = Fleet.nodes
  ) throws -> Data {
    let schedule = Schedule(
      jobClass: jobClass, resources: ResourceRequest(memoryBytes: memoryBytes), retrySafety: retrySafety,
      maxRuntimeSeconds: maxRuntimeSeconds)
    let payload = JobPayload(
      task: task ?? .diagnostic(DiagnosticTask(runSeconds: runSeconds, exitCode: exitCode)))
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed = try sealed(try encode(payload), to: recipients, by: Fleet.laptop, uniqueID: uniqueID)
    return try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: sealed)), by: Fleet.laptop,
      lifetime: lifetime, uniqueID: uniqueID, rosterVersion: rosterVersion)
  }

  /// An offer of `spec` as `attempt`, under its own job id unless told otherwise.
  func offer(_ spec: Data, attempt: Int64 = 1, jobID: String? = nil) throws -> Offer {
    Offer(
      jobID: try jobID ?? SignedObject(parsing: spec).contentHash.lowercaseHex, attempt: attempt,
      jobSpec: spec,
      offerExpiresAt: clock.unixSeconds + 60)
  }
}

/// What a heartbeat's `clock` says of the node's clock guard, without the times of an exchange.
struct GuardReport: Equatable {
  var state: HeartbeatClockState
  var highWater: Int64
  var appliedReset: Data? = nil
}

extension HeartbeatClock {
  var guardReport: GuardReport { GuardReport(state: state, highWater: highWater, appliedReset: appliedReset) }
}

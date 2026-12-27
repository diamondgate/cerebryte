import CerebryteProtocol
import Foundation

/// Priority bands, most urgent first (docs/scheduling.md).
public enum Band: String, Codable, Sendable, CaseIterable, Comparable {
  case urgent, interactive, ci, batch, background

  /// 0 for `urgent`; lower runs first.
  var rank: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.count }

  public static func < (lhs: Band, rhs: Band) -> Bool { lhs.rank < rhs.rank }
}

public enum RetrySafety: String, Codable, Sendable, CaseIterable {
  case idempotent
  case sideEffects = "side_effects"
  /// Retried like `idempotent`; resuming from the checkpoint is the worker's part.
  case checkpointed
}

/// The `job-spec` body (docs/spec/job-spec.md): what the coordinator schedules on, and the payload it
/// passes through without reading.
public struct JobSpecBody: Codable, Equatable, Sendable {
  public var schedule: Schedule
  /// Base64; opaque to the coordinator.
  public var payload: String

  public init(schedule: Schedule, payload: Data) {
    self.schedule = schedule
    self.payload = payload.base64EncodedString()
  }
}

public struct Schedule: Codable, Equatable, Sendable {
  public var jobClass: String
  /// Absent means `batch`.
  public var band: Band?
  /// Absent means none.
  public var nodeLabels: [String]?
  public var resources: ResourceRequest
  public var retrySafety: RetrySafety
  public var maxRuntimeSeconds: Int64

  public init(
    jobClass: String, band: Band? = nil, nodeLabels: [String]? = nil, resources: ResourceRequest,
    retrySafety: RetrySafety, maxRuntimeSeconds: Int64
  ) {
    self.jobClass = jobClass
    self.band = band
    self.nodeLabels = nodeLabels
    self.resources = resources
    self.retrySafety = retrySafety
    self.maxRuntimeSeconds = maxRuntimeSeconds
  }

  enum CodingKeys: String, CodingKey {
    case jobClass = "job_class"
    case band
    case nodeLabels = "node_labels"
    case resources
    case retrySafety = "retry_safety"
    case maxRuntimeSeconds = "max_runtime_seconds"
  }
}

public struct ResourceRequest: Codable, Equatable, Sendable {
  public var memoryBytes: Int64
  public var cpuMillis: Int64?
  public var gpus: Int64?
  public var macosVMSlots: Int64?

  public init(memoryBytes: Int64, cpuMillis: Int64? = nil, gpus: Int64? = nil, macosVMSlots: Int64? = nil) {
    self.memoryBytes = memoryBytes
    self.cpuMillis = cpuMillis
    self.gpus = gpus
    self.macosVMSlots = macosVMSlots
  }

  enum CodingKeys: String, CodingKey {
    case memoryBytes = "memory_bytes"
    case cpuMillis = "cpu_millis"
    case gpus
    case macosVMSlots = "macos_vm_slots"
  }
}

/// Resources with defaults applied.
public struct Resources: Equatable, Sendable {
  public var memoryBytes: Int64
  public var cpuMillis: Int64
  public var gpus: Int64
  public var macosVMSlots: Int64

  public init(memoryBytes: Int64, cpuMillis: Int64, gpus: Int64, macosVMSlots: Int64) {
    self.memoryBytes = memoryBytes
    self.cpuMillis = cpuMillis
    self.gpus = gpus
    self.macosVMSlots = macosVMSlots
  }
}

/// A schedule that passed every check, with defaults applied and labels sorted and deduplicated.
public struct ValidSchedule: Equatable, Sendable {
  public let jobClass: String
  public let band: Band
  public let nodeLabels: [String]
  public let resources: Resources
  public let retrySafety: RetrySafety
  public let maxRuntimeSeconds: Int64

  /// For schedules ``JobSpecBody/validated()`` already returned once, such as the queue's stored jobs.
  package init(
    jobClass: String, band: Band, nodeLabels: [String], resources: Resources, retrySafety: RetrySafety,
    maxRuntimeSeconds: Int64
  ) {
    self.jobClass = jobClass
    self.band = band
    self.nodeLabels = nodeLabels
    self.resources = resources
    self.retrySafety = retrySafety
    self.maxRuntimeSeconds = maxRuntimeSeconds
  }
}

/// RFC 7493 §2.2: the integers every I-JSON implementation represents exactly.
let maximumInteger: Int64 = (1 << 53) - 1

func isIJSONInteger(_ value: Int64) -> Bool { (0...maximumInteger).contains(value) }

extension JobSpecBody {
  /// Every rule of docs/spec/job-spec.md that does not depend on who submitted it.
  public func validated() throws(JobBodyError) -> ValidSchedule {
    let schedule = schedule
    guard StrictJSONBody.bytes(base64: payload) != nil else { throw .invalidBody("payload is not base64") }
    // Grant scopes match these by prefix pattern; a `*` in the value would read as one.
    guard Token.isValid(schedule.jobClass), !schedule.jobClass.contains("*") else {
      throw .invalidBody("job_class must be a token without *")
    }
    let labels = schedule.nodeLabels ?? []
    guard labels.allSatisfy({ Token.isValid($0) && !$0.contains("*") }) else {
      throw .invalidBody("node_labels must be tokens without *")
    }
    let request = schedule.resources
    let resources = Resources(
      memoryBytes: request.memoryBytes, cpuMillis: request.cpuMillis ?? 0, gpus: request.gpus ?? 0,
      macosVMSlots: request.macosVMSlots ?? 0)
    let integers = [
      resources.memoryBytes, resources.cpuMillis, resources.gpus, resources.macosVMSlots,
      schedule.maxRuntimeSeconds,
    ]
    guard integers.allSatisfy(isIJSONInteger) else { throw .invalidBody("integer out of range") }
    guard resources.memoryBytes > 0 else { throw .invalidBody("memory_bytes must be positive") }
    guard resources.gpus <= 1 else { throw .invalidBody("gpus must be 0 or 1") }
    guard resources.macosVMSlots <= 2 else { throw .invalidBody("macos_vm_slots must be 0 to 2") }
    guard schedule.maxRuntimeSeconds > 0 else { throw .invalidBody("max_runtime_seconds must be positive") }
    let band = schedule.band ?? .batch
    // Urgent is a class-assigned band (M2); no class policy exists yet.
    guard band != .urgent else { throw .bandNotAllowed }
    return ValidSchedule(
      jobClass: schedule.jobClass, band: band, nodeLabels: Array(Set(labels)).sorted(), resources: resources,
      retrySafety: schedule.retrySafety, maxRuntimeSeconds: schedule.maxRuntimeSeconds)
  }
}

/// `job-cancel`.
public struct CancelBody: Codable, Equatable, Sendable {
  public var jobID: String

  public init(jobID: String) { self.jobID = jobID }

  enum CodingKeys: String, CodingKey { case jobID = "job_id" }
}

/// `job-claim`.
public struct ClaimBody: Codable, Equatable, Sendable {
  public var waitSeconds: Int64

  public init(waitSeconds: Int64) { self.waitSeconds = waitSeconds }

  enum CodingKeys: String, CodingKey { case waitSeconds = "wait_seconds" }
}

/// `attempt-start`, and the attempts a heartbeat lists.
public struct AttemptReference: Codable, Hashable, Sendable {
  public var jobID: String
  public var attempt: Int64

  public init(jobID: String, attempt: Int64) {
    self.jobID = jobID
    self.attempt = attempt
  }

  enum CodingKeys: String, CodingKey {
    case jobID = "job_id"
    case attempt
  }
}

/// `directory-request`: always `{}`; the header says who asks and which roster version it holds.
public struct DirectoryRequestBody: Codable, Equatable, Sendable {
  public init() {}
}

/// `heartbeat`.
public struct HeartbeatBody: Codable, Equatable, Sendable {
  public var capacity: Capacity
  public var running: [AttemptReference]
  /// The node's clock guard as it signs (docs/spec/time.md, "Reset"), and the time it signed at.
  public var clock: HeartbeatClock

  public init(capacity: Capacity, running: [AttemptReference], clock: HeartbeatClock) {
    self.capacity = capacity
    self.running = running
    self.clock = clock
  }
}

/// A heartbeat's `clock`: the state of the node's clock guard and its mark, and the times the coordinator measures
/// the node's clock by. The coordinator relays a reset of exactly this mark to a node that says it is `behind`.
public struct HeartbeatClock: Codable, Equatable, Sendable {
  public var state: HeartbeatClockState
  /// The mark, Unix seconds.
  public var highWater: Int64
  /// The content hash of the latest reset the node applied, base64; absent before any.
  public var appliedReset: Data?
  /// The node's raw clock when it signed the heartbeat, Unix milliseconds, in the whole second of the header's
  /// `issued_at`.
  public var sentAtMilliseconds: Int64
  /// The last heartbeat the node had an answer to; absent before any.
  public var lastExchange: HeartbeatExchange?

  public init(
    state: HeartbeatClockState, highWater: Int64, appliedReset: Data? = nil, sentAtMilliseconds: Int64,
    lastExchange: HeartbeatExchange? = nil
  ) {
    self.state = state
    self.highWater = highWater
    self.appliedReset = appliedReset
    self.sentAtMilliseconds = sentAtMilliseconds
    self.lastExchange = lastExchange
  }

  enum CodingKeys: String, CodingKey {
    case state
    case highWater = "high_water"
    case appliedReset = "applied_reset"
    case sentAtMilliseconds = "sent_at_milliseconds"
    case lastExchange = "last_exchange"
  }

  /// - Parameter issuedAt: the heartbeat header's.
  public func validated(issuedAt: Int64) throws(JobBodyError) {
    guard isIJSONInteger(highWater) else { throw .invalidBody("high_water out of range") }
    guard appliedReset.map({ $0.count == 32 }) ?? true else {
      throw .invalidBody("applied_reset is not a content hash")
    }
    guard isIJSONInteger(sentAtMilliseconds) else {
      throw .invalidBody("sent_at_milliseconds out of range")
    }
    guard wholeSeconds(milliseconds: sentAtMilliseconds) == issuedAt else {
      throw .invalidBody("sent_at_milliseconds is not in the second of issued_at")
    }
    try lastExchange?.validated()
  }
}

/// A heartbeat the node had an answer to, by its clock, Unix milliseconds: when it signed it, and when the answer
/// came, which is the first plus the time its monotonic clock measured between them.
public struct HeartbeatExchange: Codable, Equatable, Sendable {
  public var sentAtMilliseconds: Int64
  public var receivedAtMilliseconds: Int64

  public init(sentAtMilliseconds: Int64, receivedAtMilliseconds: Int64) {
    self.sentAtMilliseconds = sentAtMilliseconds
    self.receivedAtMilliseconds = receivedAtMilliseconds
  }

  enum CodingKeys: String, CodingKey {
    case sentAtMilliseconds = "sent_at_milliseconds"
    case receivedAtMilliseconds = "received_at_milliseconds"
  }

  func validated() throws(JobBodyError) {
    guard isIJSONInteger(sentAtMilliseconds), isIJSONInteger(receivedAtMilliseconds) else {
      throw .invalidBody("last_exchange out of range")
    }
    guard receivedAtMilliseconds >= sentAtMilliseconds else {
      throw .invalidBody("last_exchange received before it was sent")
    }
  }
}

/// A clock guard's state as a heartbeat names it.
public enum HeartbeatClockState: String, Codable, Sendable, CaseIterable {
  case ok, holding, behind, unconfirmed, quarantined
}

/// A node's allocatable capacity, as it detects it.
public struct Capacity: Codable, Equatable, Sendable {
  public var memoryBytes: Int64
  public var cpuMillis: Int64
  public var gpus: Int64
  public var macosVMSlots: Int64

  public init(memoryBytes: Int64, cpuMillis: Int64, gpus: Int64, macosVMSlots: Int64) {
    self.memoryBytes = memoryBytes
    self.cpuMillis = cpuMillis
    self.gpus = gpus
    self.macosVMSlots = macosVMSlots
  }

  enum CodingKeys: String, CodingKey {
    case memoryBytes = "memory_bytes"
    case cpuMillis = "cpu_millis"
    case gpus
    case macosVMSlots = "macos_vm_slots"
  }
}

/// How an attempt ended, as its worker reports it.
public enum Outcome: String, Codable, Sendable, CaseIterable {
  case succeeded, failed, canceled
  /// The worker refused the job before starting it, for example because the spec failed its checks.
  case refused
  /// The run broke for reasons outside the job: VM crash, disk full.
  case infrastructureFailure = "infrastructure_failure"
}

/// `attempt-result`.
public struct ResultBody: Codable, Equatable, Sendable {
  public var jobID: String
  public var attempt: Int64
  public var outcome: Outcome
  public var exitCode: Int64?
  public var reason: String?

  public init(jobID: String, attempt: Int64, outcome: Outcome, exitCode: Int64? = nil, reason: String? = nil)
  {
    self.jobID = jobID
    self.attempt = attempt
    self.outcome = outcome
    self.exitCode = exitCode
    self.reason = reason
  }

  enum CodingKeys: String, CodingKey {
    case jobID = "job_id"
    case attempt, outcome
    case exitCode = "exit_code"
    case reason
  }

  /// The `reason` of the `refused` a worker answers an offer with while its clock refuses new work
  /// (docs/spec/time.md, "In the coordinator and the worker"): the coordinator offers the job again at once and never
  /// counts it toward excluding the node.
  public static let clockRefusedReason = "clock_refused"

  /// The `reason` of the `refused` a worker answers an attempt with when it was told `started` and never began it
  /// before the spec expired (docs/spec/worker.md, "Running an attempt"): the only refusal the coordinator takes from
  /// a node told `started`, and only past the spec's expiry.
  public static let jobExpiredReason = "job_expired"
}

extension Capacity {
  /// The most a node can report: the bounds ``validated()`` enforces.
  public static let largestReportable = Capacity(
    memoryBytes: maximumInteger, cpuMillis: maximumInteger, gpus: 1, macosVMSlots: 2)

  public func validated() throws(JobBodyError) {
    guard [memoryBytes, cpuMillis, gpus, macosVMSlots].allSatisfy(isIJSONInteger) else {
      throw .invalidBody("integer out of range")
    }
    guard gpus <= Self.largestReportable.gpus, macosVMSlots <= Self.largestReportable.macosVMSlots else {
      throw .invalidBody("capacity out of range")
    }
  }

  /// The most placement ever assumes of a node with these roster caps, whatever it reports: each cap, and in a
  /// dimension the roster leaves uncapped, the most a node can report. Nil when the caps name no memory or no CPU,
  /// since such a node is offered nothing.
  public static func ceiling(of caps: CapacityCaps) -> Capacity? {
    guard let memory = caps.memoryBytes, let cpu = caps.cpuMillis else { return nil }
    return largestReportable.limited(
      to: Capacity(
        memoryBytes: memory, cpuMillis: cpu, gpus: caps.gpus ?? largestReportable.gpus,
        macosVMSlots: caps.macosVMSlots ?? largestReportable.macosVMSlots))
  }

  /// What placement assumes a node has: what it reports, never more than `ceiling` in any dimension.
  public func limited(to ceiling: Capacity) -> Capacity {
    Capacity(
      memoryBytes: min(memoryBytes, ceiling.memoryBytes), cpuMillis: min(cpuMillis, ceiling.cpuMillis),
      gpus: min(gpus, ceiling.gpus), macosVMSlots: min(macosVMSlots, ceiling.macosVMSlots))
  }

  /// The same amounts, to compare with what jobs hold or ask for.
  public var resources: Resources {
    Resources(memoryBytes: memoryBytes, cpuMillis: cpuMillis, gpus: gpus, macosVMSlots: macosVMSlots)
  }
}

extension Resources {
  /// Whether these fit in `available`, in the dimensions placement checks: memory, GPUs and macOS VM slots. CPU is
  /// not checked in M0.
  public func fit(in available: Resources) -> Bool {
    memoryBytes <= available.memoryBytes && gpus <= available.gpus && macosVMSlots <= available.macosVMSlots
  }
}

extension ResultBody {
  public func validated() throws(JobBodyError) {
    // Exit codes may be negative (signals); the I-JSON range applies to the magnitude.
    if let exitCode, !(-maximumInteger...maximumInteger).contains(exitCode) {
      throw .invalidBody("exit_code out of range")
    }
    if let reason, !Token.isValid(reason) { throw .invalidBody("reason must be a token") }
  }
}

import CerebryteProtocol
import Foundation

/// The job-spec payload, v1 (docs/spec/job-spec.md, "Payload"): what the worker runs and what it will use. Only
/// the worker reads it. It is cleartext until payload sealing exists, so it carries built-in tasks with no data.
public struct JobPayload: Codable, Equatable, Sendable {
  /// Absent means none: the secret tiers the job will lease.
  public var tiers: [String]?
  /// Absent means none: the repositories the job uses, as `host/owner/name`.
  public var repos: [String]?
  public var task: JobTask

  public init(tiers: [String]? = nil, repos: [String]? = nil, task: JobTask) {
    self.tiers = tiers
    self.repos = repos
    self.task = task
  }
}

/// A built-in task, selected by `kind`.
public enum JobTask: Codable, Equatable, Sendable {
  case diagnostic(DiagnosticTask)
  /// A kind this engine does not run. It decodes, so the worker refuses it as a task it does not support rather
  /// than as a broken payload; its other members are kept only to pass the unknown-field check, never read.
  case unsupported(kind: String, members: [String: OpaqueJSON])

  public var kind: String {
    switch self {
    case .diagnostic: DiagnosticTask.kind
    case .unsupported(let kind, _): kind
    }
  }

  public var isSupported: Bool {
    if case .unsupported = self { return false }
    return true
  }

  /// Whether this engine runs the task as a job of `jobClass`. The engine reserves the class prefix `cerebryte.`:
  /// each built-in task runs only as its own class there, and that class runs nothing else.
  func runs(as jobClass: String) -> Bool {
    switch self {
    case .diagnostic: jobClass == DiagnosticTask.jobClass
    case .unsupported: false
    }
  }

  private enum CodingKeys: String, CodingKey {
    case kind
    case runSeconds = "run_seconds"
    case exitCode = "exit_code"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let kind = try container.decode(String.self, forKey: .kind)
    guard kind == DiagnosticTask.kind else {
      let members = try decoder.container(keyedBy: MemberName.self)
      var values: [String: OpaqueJSON] = [:]
      for key in members.allKeys where key.stringValue != CodingKeys.kind.rawValue {
        values[key.stringValue] = try members.decode(OpaqueJSON.self, forKey: key)
      }
      self = .unsupported(kind: kind, members: values)
      return
    }
    self = .diagnostic(
      DiagnosticTask(
        runSeconds: try container.decode(Int64.self, forKey: .runSeconds),
        exitCode: try container.decode(Int64.self, forKey: .exitCode)))
  }

  public func encode(to encoder: any Encoder) throws {
    switch self {
    case .diagnostic(let task):
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(kind, forKey: .kind)
      try container.encode(task.runSeconds, forKey: .runSeconds)
      try container.encode(task.exitCode, forKey: .exitCode)
    case .unsupported(let kind, let values):
      var container = encoder.container(keyedBy: MemberName.self)
      try container.encode(kind, forKey: MemberName(CodingKeys.kind.rawValue))
      for (name, value) in values { try container.encode(value, forKey: MemberName(name)) }
    }
  }
}

/// Waits `runSeconds`, then reports `exitCode`. It uses no network, files or processes, so it proves a node can run
/// work and nothing more.
public struct DiagnosticTask: Equatable, Sendable {
  static let kind = "diagnostic"
  /// The only class it runs as, and the only task that class runs.
  public static let jobClass = "cerebryte.diagnostic"
  static let runSecondsRange: ClosedRange<Int64> = 0...86_400
  static let exitCodeRange: ClosedRange<Int64> = 0...255

  public var runSeconds: Int64
  public var exitCode: Int64

  public init(runSeconds: Int64, exitCode: Int64) {
    self.runSeconds = runSeconds
    self.exitCode = exitCode
  }
}

/// Any JSON value. Holds the members of a task of an unknown kind, which are never read.
public indirect enum OpaqueJSON: Codable, Equatable, Sendable {
  case null
  case bool(Bool)
  case integer(Int64)
  case string(String)
  case array([OpaqueJSON])
  case object([String: OpaqueJSON])

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .integer(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([OpaqueJSON].self) {
      self = .array(value)
    } else {
      self = .object(try container.decode([String: OpaqueJSON].self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .integer(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    }
  }
}

/// A member name read as it is, for objects whose members are not fixed.
private struct MemberName: CodingKey {
  let stringValue: String
  var intValue: Int? { nil }

  init(_ name: String) { stringValue = name }
  init?(stringValue: String) { self.init(stringValue) }
  init?(intValue: Int) { nil }
}

/// A payload that passed every rule: the tiers and repos it names, and its task, supported or not.
public struct ValidPayload: Equatable, Sendable {
  public let tiers: Set<String>
  public let repos: Set<String>
  public let task: JobTask
}

/// Why a payload was refused. Only the worker reads payloads, so this is its refusal `invalid_payload`, never a
/// submit error.
public struct InvalidPayload: Error, Equatable, Sendable {
  /// The strict-decoding reason, or the rule broken.
  public let detail: String

  public init(detail: String) { self.detail = detail }

  public var reason: String { "invalid_payload" }
}

extension JobSpecBody {
  /// Most tiers, and most repos, a payload may list.
  static let maximumListed = 16

  /// The payload decoded under the rules of every signed body, then checked against the payload's own rules.
  public func decodedPayload() throws(InvalidPayload) -> ValidPayload {
    guard let bytes = Data(base64Encoded: payload) else {
      throw InvalidPayload(detail: "payload is not base64")
    }
    let decoded: JobPayload
    do {
      decoded = try StrictJSONBody.decode(JobPayload.self, from: bytes)
    } catch {
      throw InvalidPayload(detail: error.rawValue)
    }
    let tiers = decoded.tiers ?? []
    let repos = decoded.repos ?? []
    guard tiers.count <= Self.maximumListed else {
      throw InvalidPayload(detail: "tiers lists at most 16 entries")
    }
    guard repos.count <= Self.maximumListed else {
      throw InvalidPayload(detail: "repos lists at most 16 entries")
    }
    // Grant scopes match these by prefix pattern; a `*` in the value would read as one.
    guard tiers.allSatisfy(Self.isMatchableToken) else {
      throw InvalidPayload(detail: "tiers must be tokens without *")
    }
    guard repos.allSatisfy(Self.isRepo) else {
      throw InvalidPayload(detail: "repos must be host/owner/name without *")
    }
    switch decoded.task {
    case .diagnostic(let task):
      guard DiagnosticTask.runSecondsRange.contains(task.runSeconds) else {
        throw InvalidPayload(detail: "run_seconds must be 0 to 86400")
      }
      guard DiagnosticTask.exitCodeRange.contains(task.exitCode) else {
        throw InvalidPayload(detail: "exit_code must be 0 to 255")
      }
    case .unsupported(let kind, _):
      guard Token.isValid(kind) else { throw InvalidPayload(detail: "task kind must be a token") }
    }
    return ValidPayload(tiers: Set(tiers), repos: Set(repos), task: decoded.task)
  }

  private static func isMatchableToken(_ value: String) -> Bool {
    Token.isValid(value) && !value.contains("*")
  }

  private static func isRepo(_ value: String) -> Bool {
    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
    return isMatchableToken(value) && parts.count == 3 && parts.allSatisfy { !$0.isEmpty }
  }
}

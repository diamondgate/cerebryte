import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

/// Why a schedule was refused: its decoding or one of its rules.
private enum ScheduleError: Error {
  case body(StrictJSONBodyError)
  case rule(JobBodyError)

  var reason: String {
    switch self {
    case .body(let error): error.rawValue
    case .rule(let error): error.reason
    }
  }
}

private func schedule(_ json: String) throws(ScheduleError) -> ValidSchedule {
  let body = Data(#"{"schedule": \#(json), "payload": "aGVsbG8="}"#.utf8)
  let decoded: JobSpecBody
  do {
    decoded = try StrictJSONBody.decode(JobSpecBody.self, from: body)
  } catch {
    throw .body(error)
  }
  do {
    return try decoded.validated()
  } catch {
    throw .rule(error)
  }
}

private let minimal =
  #"{"job_class": "build", "resources": {"memory_bytes": 1024}, "retry_safety": "idempotent", "max_runtime_seconds": 60}"#

@Test(.timeLimit(.minutes(1))) func aMinimalScheduleGetsItsDefaults() throws {
  let parsed = try schedule(minimal)
  #expect(parsed.band == .batch)
  #expect(parsed.nodeLabels == [])
  #expect(parsed.resources == Resources(memoryBytes: 1024, cpuMillis: 0, gpus: 0, macosVMSlots: 0))
  #expect(parsed.retrySafety == .idempotent)
}

@Test(.timeLimit(.minutes(1))) func labelsAreSortedAndDeduplicated() throws {
  let parsed = try schedule(
    #"{"job_class": "build", "node_labels": ["macos", "apple-silicon", "macos"], "resources": {"memory_bytes": 1}, "retry_safety": "checkpointed", "max_runtime_seconds": 1}"#
  )
  #expect(parsed.nodeLabels == ["apple-silicon", "macos"])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1, "priority": 1}"#,
      "unknown_field"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1, "disk": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "unknown_field"
    ),
    (
      #"{"job_class": "build", "band": null, "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "unknown_field"
    ),
    (
      #"{"job_class": "build", "job_class": "test", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "duplicate_member_name"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1.0}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "non_integer_number"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1e3}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "non_integer_number"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 9007199254740992}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 0}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": -1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1, "gpus": 2}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1, "macos_vm_slots": 3}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 0}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build me", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "node_labels": [""], "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build*", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "node_labels": ["mac*"], "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "invalid_body"
    ),
    (
      #"{"job_class": "build", "band": "urgent", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "band_not_allowed"
    ),
    (
      #"{"job_class": "build", "band": "highest", "resources": {"memory_bytes": 1}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "malformed_body"
    ),
    (
      #"{"job_class": "build", "resources": {"memory_bytes": 1}, "retry_safety": "maybe", "max_runtime_seconds": 1}"#,
      "malformed_body"
    ),
    (
      #"{"job_class": "build", "resources": {}, "retry_safety": "idempotent", "max_runtime_seconds": 1}"#,
      "malformed_body"
    ),
  ])
func invalidSchedulesAreRefused(json: String, reason: String) {
  #expect(throws: (any Error).self) { try schedule(json) }
  do {
    _ = try schedule(json)
  } catch {
    #expect(error.reason == reason)
  }
}

@Test(.timeLimit(.minutes(1))) func aByteOrderMarkIsRefused() {
  let body = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"schedule": \#(minimal), "payload": ""}"#.utf8)
  #expect(throws: StrictJSONBodyError.malformedBody) {
    try StrictJSONBody.decode(JobSpecBody.self, from: body)
  }
}

@Test(.timeLimit(.minutes(1))) func aPayloadThatIsNotBase64IsRefused() throws {
  let body = Data(#"{"schedule": \#(minimal), "payload": "not base64!"}"#.utf8)
  let decoded = try StrictJSONBody.decode(JobSpecBody.self, from: body)
  #expect(throws: JobBodyError.invalidBody("payload is not base64")) { try decoded.validated() }
}

/// The payload is a byte member, so canonical base64 alone spells it (docs/spec/signed-object.md, "Conventions"):
/// a spec refuses any other spelling of a box, and the payload's box is never read from one. The bytes begin with
/// the box version, so a lenient decoder would read them as a box, which the box's parser refuses.
@Test(.timeLimit(.minutes(1)), arguments: NonCanonicalBase64.allCases)
func aPayloadNotInCanonicalBase64IsRefused(form: NonCanonicalBase64) throws {
  let spelling = try #require(form.spelling(of: Data([0x00, 0x01, 0xFF, 0x03])))
  let text = try #require(String(data: JSONEncoder().encode(spelling), encoding: .utf8))
  let body = Data(#"{"schedule": \#(minimal), "payload": \#(text)}"#.utf8)
  let decoded = try StrictJSONBody.decode(JobSpecBody.self, from: body)
  #expect(throws: JobBodyError.invalidBody("payload is not base64")) { try decoded.validated() }
  #expect(throws: PayloadSealRejection.notSealed) { try decoded.sealedPayload() }
}

@Test(.timeLimit(.minutes(1))) func resultBodiesCheckTheirValues() throws {
  #expect(throws: Never.self) {
    try ResultBody(jobID: "x", attempt: 1, outcome: .failed, exitCode: -9).validated()
  }
  #expect(throws: JobBodyError.self) {
    try ResultBody(jobID: "x", attempt: 1, outcome: .failed, reason: "two words").validated()
  }
  #expect(throws: JobBodyError.self) {
    try ResultBody(jobID: "x", attempt: 1, outcome: .failed, exitCode: Int64.min).validated()
  }
}

@Test(.timeLimit(.minutes(1))) func capacitiesCheckTheirRanges() {
  #expect(throws: JobBodyError.self) {
    try Capacity(memoryBytes: 1, cpuMillis: 1, gpus: 2, macosVMSlots: 0).validated()
  }
  #expect(throws: JobBodyError.self) {
    try Capacity(memoryBytes: -1, cpuMillis: 1, gpus: 0, macosVMSlots: 0).validated()
  }
}

@Test(.timeLimit(.minutes(1))) func jobIDsAreExactlyLowercaseHex() {
  let hex = String(repeating: "ab", count: 32)
  #expect(Data(lowercaseHex: hex, count: 32)?.lowercaseHex == hex)
  #expect(Data(lowercaseHex: hex.uppercased(), count: 32) == nil)
  #expect(Data(lowercaseHex: String(hex.dropLast()), count: 32) == nil)
  #expect(Data(lowercaseHex: hex + "00", count: 32) == nil)
  #expect(Data(lowercaseHex: String(repeating: "zz", count: 32), count: 32) == nil)
}

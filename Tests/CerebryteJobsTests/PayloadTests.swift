import CerebryteJobs
import Foundation
import Testing

// The job payload, v1 (docs/spec/job-spec.md, "Payload"). Only the worker reads it, so every refusal here is
// `invalid_payload` with a detail, never a submit error.

private let diagnostic = #"{"kind": "diagnostic", "run_seconds": 5, "exit_code": 0}"#

private func spec(payload: Data) -> JobSpecBody {
  JobSpecBody(
    schedule: Schedule(
      jobClass: "cerebryte.diagnostic", resources: ResourceRequest(memoryBytes: 1), retrySafety: .idempotent,
      maxRuntimeSeconds: 60),
    payload: payload)
}

private func payload(_ json: String) throws(InvalidPayload) -> ValidPayload {
  try spec(payload: Data(json.utf8)).decodedPayload()
}

private func refusal(_ json: String) -> String? {
  do {
    _ = try payload(json)
    return nil
  } catch {
    return error.detail
  }
}

@Test(.timeLimit(.minutes(1))) func aMinimalPayloadNamesNoTiersAndNoRepos() throws {
  let decoded = try payload(#"{"task": \#(diagnostic)}"#)
  #expect(decoded.tiers == [])
  #expect(decoded.repos == [])
  #expect(decoded.task == .diagnostic(DiagnosticTask(runSeconds: 5, exitCode: 0)))
}

@Test(.timeLimit(.minutes(1))) func tiersAndReposAreSetsOfWhatThePayloadNames() throws {
  let decoded = try payload(
    #"{"tiers": ["routine", "guarded", "routine"], "repos": ["github.com/acme/app"], "task": \#(diagnostic)}"#
  )
  #expect(decoded.tiers == ["routine", "guarded"])
  #expect(decoded.repos == ["github.com/acme/app"])
}

@Test(.timeLimit(.minutes(1))) func theDiagnosticTaskTakesItsWholeRange() throws {
  for (seconds, code) in [(0, 0), (86_400, 255)] {
    let decoded = try payload(
      #"{"task": {"kind": "diagnostic", "run_seconds": \#(seconds), "exit_code": \#(code)}}"#)
    #expect(decoded.task == .diagnostic(DiagnosticTask(runSeconds: Int64(seconds), exitCode: Int64(code))))
  }
}

/// A newer kind, with members this engine does not know, still decodes, so the worker can refuse it as a task it
/// does not run rather than as a broken payload.
@Test(.timeLimit(.minutes(1))) func aTaskOfAnUnknownKindDecodesAsUnsupported() throws {
  let decoded = try payload(
    #"{"task": {"kind": "container", "image": "x", "env": {"A": [1, {"b": null}]}}}"#)
  #expect(decoded.task.kind == "container")
  #expect(decoded.task.isSupported == false)
  #expect(try payload(#"{"task": \#(diagnostic)}"#).task.isSupported)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"task": \#(diagnostic), "extra": 1}"#, "unknown_field"),
    (#"{"task": {"kind": "diagnostic", "run_seconds": 5, "exit_code": 0, "shell": "rm"}}"#, "unknown_field"),
    (#"{"tiers": null, "task": \#(diagnostic)}"#, "unknown_field"),
    (#"{"task": \#(diagnostic), "task": \#(diagnostic)}"#, "duplicate_member_name"),
    (
      #"{"task": {"kind": "diagnostic", "run_seconds": 5, "run_seconds": 6, "exit_code": 0}}"#,
      "duplicate_member_name"
    ),
    (#"{"task": {"kind": "diagnostic", "run_seconds": 5.0, "exit_code": 0}}"#, "non_integer_number"),
    (#"{"task": {"kind": "diagnostic", "run_seconds": 1e1, "exit_code": 0}}"#, "non_integer_number"),
    (#"{"t\#u{e4}sk": \#(diagnostic)}"#, "non_ascii_member_name"),
    (#"{"tiers": []}"#, "malformed_body"),
    (#"{"task": {"run_seconds": 5, "exit_code": 0}}"#, "malformed_body"),
    (#"{"task": {"kind": "diagnostic", "exit_code": 0}}"#, "malformed_body"),
    (#"{"task": {"kind": 1}}"#, "malformed_body"),
    (#"{"tiers": "routine", "task": \#(diagnostic)}"#, "malformed_body"),
    (#"["task"]"#, "malformed_body"),
    ("not json", "malformed_body"),
    (
      #"{"task": {"kind": "diagnostic", "run_seconds": -1, "exit_code": 0}}"#,
      "run_seconds must be 0 to 86400"
    ),
    (
      #"{"task": {"kind": "diagnostic", "run_seconds": 86401, "exit_code": 0}}"#,
      "run_seconds must be 0 to 86400"
    ),
    (#"{"task": {"kind": "diagnostic", "run_seconds": 5, "exit_code": 256}}"#, "exit_code must be 0 to 255"),
    (#"{"task": {"kind": "diagnostic", "run_seconds": 5, "exit_code": -1}}"#, "exit_code must be 0 to 255"),
    (#"{"task": {"kind": "two words"}}"#, "task kind must be a token"),
    (#"{"tiers": ["gu*"], "task": \#(diagnostic)}"#, "tiers must be tokens without *"),
    (#"{"tiers": [""], "task": \#(diagnostic)}"#, "tiers must be tokens without *"),
    (#"{"tiers": ["a b"], "task": \#(diagnostic)}"#, "tiers must be tokens without *"),
    (#"{"repos": ["github.com/acme/*"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (#"{"repos": ["github.com/acme"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (
      #"{"repos": ["github.com/acme/app/x"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
    (#"{"repos": ["github.com//app"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (#"{"repos": ["/acme/app"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (
      #"{"repos": ["GitHub.com/acme/app"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
    (#"{"repos": ["github.com/../app"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (#"{"repos": ["github.com/./app"], "task": \#(diagnostic)}"#, "repos must be lowercase host/owner/name"),
    (
      #"{"repos": ["github.com/acme/a\\pp"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
    (
      #"{"repos": ["github.com/acme/app?x"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
    (
      #"{"repos": ["github.com/acme/app#x"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
    (
      #"{"repos": ["github.com/acme/a%20b"], "task": \#(diagnostic)}"#,
      "repos must be lowercase host/owner/name"
    ),
  ])
func invalidPayloadsAreRefused(json: String, detail: String) {
  #expect(refusal(json) == detail)
}

@Test(.timeLimit(.minutes(1))) func lowercaseRepositoryNamesAreAccepted() throws {
  let decoded = try payload(
    #"{"repos": ["github.com/acme/app", "git.example.org/team-1/my_repo.git"], "task": \#(diagnostic)}"#)
  #expect(decoded.repos == ["github.com/acme/app", "git.example.org/team-1/my_repo.git"])
  // A token, so at most 255 bytes.
  let long = "github.com/acme/" + String(repeating: "a", count: 240)
  #expect(try payload(#"{"repos": ["\#(long.dropLast())"], "task": \#(diagnostic)}"#).repos.count == 1)
  #expect(
    refusal(#"{"repos": ["\#(long)"], "task": \#(diagnostic)}"#) == "repos must be lowercase host/owner/name")
}

@Test(.timeLimit(.minutes(1))) func tiersAndReposListAtMostSixteenEntries() throws {
  func list(_ count: Int) -> String {
    "[" + (0..<count).map { #""github.com/o/r\#($0)""# }.joined(separator: ",") + "]"
  }
  #expect(
    try payload(#"{"tiers": \#(list(16).replacingOccurrences(of: "/", with: "-")), "task": \#(diagnostic)}"#)
      .tiers.count == 16)
  #expect(try payload(#"{"repos": \#(list(16)), "task": \#(diagnostic)}"#).repos.count == 16)
  #expect(
    refusal(#"{"tiers": \#(list(17).replacingOccurrences(of: "/", with: "-")), "task": \#(diagnostic)}"#)
      == "tiers lists at most 16 entries")
  #expect(refusal(#"{"repos": \#(list(17)), "task": \#(diagnostic)}"#) == "repos lists at most 16 entries")
  // Counted as listed: a duplicate counts toward the limit.
  let repeated = "[" + (Array(0..<16) + [0]).map { #""github.com/o/r\#($0)""# }.joined(separator: ",") + "]"
  #expect(refusal(#"{"repos": \#(repeated), "task": \#(diagnostic)}"#) == "repos lists at most 16 entries")
  #expect(
    refusal(#"{"tiers": \#(repeated.replacingOccurrences(of: "/", with: "-")), "task": \#(diagnostic)}"#)
      == "tiers lists at most 16 entries")
}

@Test(.timeLimit(.minutes(1))) func aPayloadWithAByteOrderMarkIsRefused() {
  let bytes = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"task": \#(diagnostic)}"#.utf8)
  #expect(throws: InvalidPayload(detail: "malformed_body")) { try spec(payload: bytes).decodedPayload() }
}

@Test(.timeLimit(.minutes(1))) func aPayloadThatIsNotBase64IsInvalid() {
  var body = spec(payload: Data())
  body.payload = "not base64!"
  #expect(throws: InvalidPayload(detail: "payload is not base64")) { try body.decodedPayload() }
}

@Test(.timeLimit(.minutes(1))) func everyRefusalIsInvalidPayload() {
  #expect(InvalidPayload(detail: "x").reason == "invalid_payload")
}

import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Heartbeat vectors (spec/vectors/heartbeat.json, docs/spec/job-spec.md, "heartbeat"): exact heartbeat bodies, with
// and without the node's `clock`, and the clock a coordinator takes from each or the reason it refuses the body, so
// another implementation can check its own. The file holds no keys, so it is generated deterministically.
// Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func heartbeatVectorsCheckAsSpecified() throws {
  #expect(try HeartbeatVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1))) func heartbeatVectorsAreTheGeneratorsOutput() throws {
  #expect(
    try HeartbeatVectorFile.encoded(HeartbeatVectorFile.generated())
      == Data(contentsOf: HeartbeatVectorFile.url))
}

/// A clock absent, present without `applied_reset` and with a content hash, taken; a hash of the wrong length, one
/// that is not base64 and an unknown member, refused.
@Test(.timeLimit(.minutes(1))) func heartbeatVectorsCoverTheClockAndTheAppliedReset() throws {
  let cases = try HeartbeatVectorFile.load().cases
  #expect(cases.contains { $0.refused == nil && $0.clock == nil })
  #expect(cases.contains { $0.refused == nil && $0.clock != nil && $0.clock?.appliedReset == nil })
  #expect(cases.contains { $0.refused == nil && $0.clock?.appliedReset?.count == 32 })
  #expect(
    Set(cases.compactMap(\.refused)) == ["invalid_body", "malformed_body", "unknown_field"])
}

/// The coordinator answers each case as it says, signed by a node and sent as any heartbeat is: refused with its
/// reason, or taken. Each is signed a second after the last, so none is stale.
@Test(.timeLimit(.minutes(1))) func theCoordinatorAnswersEachHeartbeatCaseAsItSays() async throws {
  let harness = try Harness()
  for vectorCase in try HeartbeatVectorFile.load().cases {
    harness.clock.advance(by: 1)
    let signed = try harness.fleet.sign(.heartbeat, body: vectorCase.body, by: Fleet.mac)
    let reason = await refusal { _ = try await harness.queue.heartbeat(signed) }
    #expect(reason == vectorCase.refused, "\(vectorCase.name)")
  }
}

private func refusal(_ body: () async throws -> Void) async -> String? {
  do {
    try await body()
    return nil
  } catch {
    return (error as? QueueRejection)?.reason
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeHeartbeatVectors() throws {
  try HeartbeatVectorFile.encoded(HeartbeatVectorFile.generated()).write(to: HeartbeatVectorFile.url)
}

// MARK: - File format

struct HeartbeatVectorFile: Codable {
  static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/heartbeat.json")

  var description: String
  var cases: [HeartbeatVectorCase]

  static func load() throws -> HeartbeatVectorFile {
    try JSONDecoder().decode(HeartbeatVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: HeartbeatVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() -> [String] {
    cases.filter { $0.expected != HeartbeatVectorCase.taken(of: $0.body) }.map(\.name)
  }

  static func generated() -> HeartbeatVectorFile {
    HeartbeatVectorFile(
      description: """
        heartbeat bodies as exact bytes, base64, and what a coordinator takes of each: the node's clock, absent \
        when the body has none, or the reason it refuses the body, strict parsing's first. applied_reset is the \
        content hash of the latest reset the node applied, base64, 32 bytes. See docs/spec/job-spec.md, \
        "heartbeat", and docs/spec/time.md, "Delivery".
        """,
      cases: [
        .init("no clock", #"{\#(prefix)}"#),
        .init(
          "a clock without applied_reset",
          #"{\#(prefix), "clock": {"state": "behind", "high_water": 1800003600}}"#),
        .init(
          "a clock naming the reset applied",
          #"{\#(prefix), "clock": {"state": "quarantined", "high_water": 1800000000, "applied_reset": "\#(hash(32))"}}"#
        ),
        .init(
          "taken in another member order and spacing",
          #"{"clock":{"applied_reset":"\#(hash(32))","high_water":1800000000,"state":"ok"},\#(prefix)}"#),
        .init(
          "an applied_reset of 31 bytes",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": "\#(hash(31))"}}"#
        ),
        .init(
          "an applied_reset of 33 bytes",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": "\#(hash(33))"}}"#
        ),
        .init(
          "an empty applied_reset",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": ""}}"#),
        .init(
          "an applied_reset not base64",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": "not base64!"}}"#
        ),
        .init(
          "an applied_reset without its padding",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": "\#(hash(32).dropLast())"}}"#
        ),
        .init(
          "an applied_reset in hex",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": "\#(hex(32))"}}"#
        ),
        .init(
          "a null applied_reset",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": null}}"#),
        .init(
          "an unknown clock member",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "offset_milliseconds": 3}}"#),
        .init("a null clock", #"{\#(prefix), "clock": null}"#),
        .init("an unknown state", #"{\#(prefix), "clock": {"state": "fast", "high_water": 1800000000}}"#),
        .init("a clock without high_water", #"{\#(prefix), "clock": {"state": "ok"}}"#),
        .init(
          "a high_water past 2^53 - 1",
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 9007199254740992}}"#),
      ])
  }

  /// Every member but `clock` of a heartbeat taken whole.
  private static let prefix =
    #""capacity": {"memory_bytes": 17179869184, "cpu_millis": 8000, "gpus": 1, "macos_vm_slots": 2}, "running": []"#

  /// `count` bytes counting up from 1, base64.
  private static func hash(_ count: Int) -> String {
    Data((1...count).map { UInt8($0) }).base64EncodedString()
  }

  /// `count` bytes counting up from 1, as lowercase hex.
  private static func hex(_ count: Int) -> String {
    Data((1...count).map { UInt8($0) }).lowercaseHex
  }
}

/// A heartbeat body as exact bytes, and what a coordinator takes of it: the reason it refuses it, or the clock it
/// reports, if any.
struct HeartbeatVectorCase: Codable {
  /// What the coordinator takes of a body.
  struct Taken: Equatable {
    var refused: String?
    var clock: HeartbeatClock?
  }

  var name: String
  var bodyBase64: String
  var refused: String?
  var clock: HeartbeatClock?

  enum CodingKeys: String, CodingKey {
    case name
    case bodyBase64 = "body_base64"
    case refused, clock
  }

  init(_ name: String, _ json: String) {
    self.name = name
    bodyBase64 = Data(json.utf8).base64EncodedString()
    let taken = Self.taken(of: Data(json.utf8))
    refused = taken.refused
    clock = taken.clock
  }

  var body: Data { Data(base64Encoded: bodyBase64) ?? Data() }

  var expected: Taken { Taken(refused: refused, clock: clock) }

  /// What the coordinator takes of `body`: refused for strict parsing's reason first, then for the clock's rules.
  static func taken(of body: Data) -> Taken {
    switch Result(catching: { () throws(StrictJSONBodyError) in
      try StrictJSONBody.decode(HeartbeatBody.self, from: body)
    }) {
    case .success(let decoded):
      switch Result(catching: { () throws(JobBodyError) in try decoded.clock?.validated() }) {
      case .success: return Taken(refused: nil, clock: decoded.clock)
      case .failure(let error): return Taken(refused: error.reason, clock: nil)
      }
    case .failure(let error):
      return Taken(refused: error.rawValue, clock: nil)
    }
  }
}

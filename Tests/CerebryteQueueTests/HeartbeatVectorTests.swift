import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

// Heartbeat vectors (spec/vectors/heartbeat.json, docs/spec/job-spec.md, "heartbeat"): exact heartbeat bodies, with
// and without the node's `clock`, each with the `issued_at` of the header it is signed under, and the clock a
// coordinator takes from each or the reason it refuses the body, so another implementation can check its own. The
// file holds no keys, so it is generated deterministically.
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

/// A clock without `applied_reset` and with a content hash, taken; no clock at all, a hash of the wrong length, one
/// that is not base64 or not canonical base64, an unknown member and a time that is not an integer, refused.
@Test(.timeLimit(.minutes(1))) func heartbeatVectorsCoverTheClockAndTheAppliedReset() throws {
  let cases = try HeartbeatVectorFile.load().cases
  #expect(cases.contains { $0.refused == nil && $0.clock != nil && $0.clock?.appliedReset == nil })
  #expect(cases.contains { $0.refused == nil && $0.clock?.appliedReset?.count == 32 })
  #expect(cases.filter { $0.refused == nil }.allSatisfy { $0.clock != nil })
  #expect(cases.first { $0.name == "no clock" }?.refused == "malformed_body")
  #expect(cases.first { $0.name == "an applied_reset with an unused bit set" }?.refused == "malformed_body")
  #expect(
    Set(cases.compactMap(\.refused)) == [
      "invalid_body", "malformed_body", "non_integer_number", "unknown_field",
    ])
}

/// A clock with the time it was signed at, taken in every millisecond of its header's second and refused in the
/// seconds either side, and refused without it, an echo or not; an echo of the last exchange, taken with no time
/// between its two and refused received before it was sent.
@Test(.timeLimit(.minutes(1))) func heartbeatVectorsCoverTheTimesOfAnExchange() throws {
  let cases = try HeartbeatVectorFile.load().cases
  let taken = cases.filter { $0.refused == nil }.compactMap(\.clock)
  let sentAt = taken.map(\.sentAtMilliseconds)
  #expect(taken.contains { $0.lastExchange == nil })
  #expect(sentAt.contains { $0 % 1_000 == 0 })
  #expect(sentAt.contains { $0 % 1_000 == 999 })
  #expect(
    taken.contains { $0.lastExchange.map { $0.receivedAtMilliseconds == $0.sentAtMilliseconds } ?? false })
  let refusedBodies = cases.filter { $0.refused == "invalid_body" }.map(\.name)
  for name in [
    "a sent_at_milliseconds in the second before issued_at",
    "a sent_at_milliseconds in the second after issued_at",
    "an echo received before it was sent",
  ] {
    #expect(refusedBodies.contains(name), "\(name)")
  }
  let malformed = cases.filter { $0.refused == "malformed_body" }.map(\.name)
  for name in ["a clock without sent_at_milliseconds", "an echo without the time this one was signed at"] {
    #expect(malformed.contains(name), "\(name)")
  }
}

/// The coordinator answers each case as it says, signed by a node at its `issued_at` and sent then as any heartbeat
/// is: refused with its reason, or taken. Each is issued after the last, so none is stale.
@Test(.timeLimit(.minutes(1))) func theCoordinatorAnswersEachHeartbeatCaseAsItSays() async throws {
  let harness = try Harness()
  for vectorCase in try HeartbeatVectorFile.load().cases {
    harness.clock.advance(by: TimeInterval(vectorCase.issuedAt - harness.clock.unixSeconds))
    let signed = try harness.fleet.sign(
      .heartbeat, body: vectorCase.body, by: Fleet.mac, issuedAt: vectorCase.issuedAt)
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
    cases.filter { $0.expected != HeartbeatVectorCase.taken(of: $0.body, issuedAt: $0.issuedAt) }.map(\.name)
  }

  static func generated() -> HeartbeatVectorFile {
    HeartbeatVectorFile(
      description: """
        heartbeat bodies as exact bytes, base64, and what a coordinator takes of each: the node's clock, or the \
        reason it refuses the body, strict parsing's first. applied_reset is the content hash of the latest reset \
        the node applied, base64, 32 bytes. sent_at_milliseconds is the node's clock when it signed the \
        heartbeat, in the whole second of its header's issued_at; last_exchange, the times of the last heartbeat \
        it had an answer to: when it signed that one, and when the answer came. See \
        docs/spec/job-spec.md, "heartbeat", and docs/spec/time.md, "Delivery" and "Measurement".
        """,
      cases: clockCases + exchangeCases + spellingCases)
  }

  /// The clock's state, mark and applied reset, each case signed a second after the last, a quarter second into it.
  private static let clockCases: [HeartbeatVectorCase] = {
    let cases: [(String, (String) -> String)] = [
      ("no clock", { _ in #"{\#(prefix)}"# }),
      (
        "a clock without applied_reset",
        { sent in #"{\#(prefix), "clock": {"state": "behind", "high_water": 1800003600, \#(sent)}}"# }
      ),
      (
        "a clock naming the reset applied",
        { sent in
          #"{\#(prefix), "clock": {"state": "quarantined", "high_water": 1800000000, "applied_reset": "\#(hash(32))", \#(sent)}}"#
        }
      ),
      (
        "taken in another member order and spacing",
        { sent in
          #"{"clock":{\#(sent.filter { $0 != " " }),"applied_reset":"\#(hash(32))","high_water":1800000000,"state":"ok"},\#(prefix)}"#
        }
      ),
      (
        "a clock without sent_at_milliseconds",
        { _ in #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000}}"# }
      ),
      ("an applied_reset of 31 bytes", { sent in clock(appliedReset: #""\#(hash(31))""#, sent) }),
      ("an applied_reset of 33 bytes", { sent in clock(appliedReset: #""\#(hash(33))""#, sent) }),
      ("an empty applied_reset", { sent in clock(appliedReset: #""""#, sent) }),
      ("an applied_reset not base64", { sent in clock(appliedReset: #""not base64!""#, sent) }),
      (
        "an applied_reset without its padding",
        { sent in clock(appliedReset: #""\#(hash(32).dropLast())""#, sent) }
      ),
      ("an applied_reset in hex", { sent in clock(appliedReset: #""\#(hex(32))""#, sent) }),
      ("a null applied_reset", { sent in clock(appliedReset: "null", sent) }),
      (
        "an unknown clock member",
        { sent in
          #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, \#(sent), "offset_milliseconds": 3}}"#
        }
      ),
      ("a null clock", { _ in #"{\#(prefix), "clock": null}"# }),
      (
        "an unknown state",
        { sent in #"{\#(prefix), "clock": {"state": "fast", "high_water": 1800000000, \#(sent)}}"# }
      ),
      ("a clock without high_water", { sent in #"{\#(prefix), "clock": {"state": "ok", \#(sent)}}"# }),
      (
        "a high_water past 2^53 - 1",
        { sent in #"{\#(prefix), "clock": {"state": "ok", "high_water": 9007199254740992, \#(sent)}}"# }
      ),
    ]
    return cases.enumerated().map { index, entry in
      let issuedAt = Fleet.start + Int64(index) + 1
      return HeartbeatVectorCase(entry.0, entry.1(#""sent_at_milliseconds": \#(issuedAt * 1_000 + 250)"#))
        .issued(at: issuedAt)
    }
  }()

  /// A body whose clock is `ok`, names `appliedReset` as written and says it was signed at `sent`.
  private static func clock(appliedReset: String, _ sent: String) -> String {
    #"{\#(prefix), "clock": {"state": "ok", "high_water": 1800000000, "applied_reset": \#(appliedReset), \#(sent)}}"#
  }

  /// The times of an exchange, each case signed a second after the last, from a minute past the start.
  private static let exchangeCases: [HeartbeatVectorCase] = {
    let cases: [(String, (Int64) -> String)] = [
      ("a clock with the time it was signed at", { at in clock(sentAt: at * 1_000 + 250) }),
      ("the first millisecond of the second", { at in clock(sentAt: at * 1_000) }),
      ("the last millisecond of the second", { at in clock(sentAt: at * 1_000 + 999) }),
      (
        "a clock with the last exchange",
        { at in
          clock(
            sentAt: at * 1_000 + 3,
            echo:
              #"{"sent_at_milliseconds": \#(at * 1_000 - 14_997), "received_at_milliseconds": \#(at * 1_000 - 14_960)}"#
          )
        }
      ),
      (
        "an echo received the millisecond it was sent",
        { at in
          clock(
            sentAt: at * 1_000,
            echo:
              #"{"sent_at_milliseconds": \#(at * 1_000 - 15_000), "received_at_milliseconds": \#(at * 1_000 - 15_000)}"#
          )
        }
      ),
      (
        "an echo without the time this one was signed at",
        { at in
          clock(
            echo:
              #"{"sent_at_milliseconds": \#(at * 1_000 - 15_000), "received_at_milliseconds": \#(at * 1_000 - 14_980)}"#
          )
        }
      ),
      ("a sent_at_milliseconds in the second before issued_at", { at in clock(sentAt: at * 1_000 - 1) }),
      ("a sent_at_milliseconds in the second after issued_at", { at in clock(sentAt: at * 1_000 + 1_000) }),
      ("a sent_at_milliseconds past 2^53 - 1", { _ in clock(sentAt: 9_007_199_254_740_992) }),
      ("a sent_at_milliseconds not an integer", { at in clock(sentAt: "\(at * 1_000).5") }),
      ("a null sent_at_milliseconds", { _ in clock(sentAt: "null") }),
      (
        "an echo received before it was sent",
        { at in
          clock(
            sentAt: at * 1_000,
            echo:
              #"{"sent_at_milliseconds": \#(at * 1_000 - 15_000), "received_at_milliseconds": \#(at * 1_000 - 15_001)}"#
          )
        }
      ),
      (
        "an echo past 2^53 - 1",
        { at in
          clock(
            sentAt: at * 1_000,
            echo: #"{"sent_at_milliseconds": 9007199254740992, "received_at_milliseconds": 9007199254740993}"#
          )
        }
      ),
      (
        "an echo without received_at_milliseconds",
        { at in clock(sentAt: at * 1_000, echo: #"{"sent_at_milliseconds": \#(at * 1_000 - 15_000)}"#) }
      ),
      (
        "an unknown member in the echo",
        { at in
          clock(
            sentAt: at * 1_000,
            echo:
              #"{"sent_at_milliseconds": \#(at * 1_000 - 15_000), "received_at_milliseconds": \#(at * 1_000 - 14_980), "round_trip_milliseconds": 20}"#
          )
        }
      ),
      ("a null last_exchange", { at in clock(sentAt: at * 1_000, echo: "null") }),
    ]
    return cases.enumerated().map { index, entry in
      let issuedAt = Fleet.start + 60 + Int64(index)
      return HeartbeatVectorCase(entry.0, entry.1(issuedAt)).issued(at: issuedAt)
    }
  }()

  /// An applied reset of 32 bytes with an unused bit of its base64 set, which a lenient decoder reads as those bytes,
  /// signed two minutes past the start.
  private static let spellingCases: [HeartbeatVectorCase] = {
    let issuedAt = Fleet.start + 120
    let spelling = NonCanonicalBase64.unusedBitsSet.spelling(of: Data((1...32).map { UInt8($0) })) ?? ""
    let sent = #""sent_at_milliseconds": \#(issuedAt * 1_000 + 250)"#
    return [
      HeartbeatVectorCase(
        "an applied_reset with an unused bit set", clock(appliedReset: #""\#(spelling)""#, sent)
      )
      .issued(at: issuedAt)
    ]
  }()

  /// A body whose clock has the members given.
  private static func clock(sentAt: Int64, echo: String? = nil) -> String {
    clock(sentAt: "\(sentAt)", echo: echo)
  }

  private static func clock(sentAt: String? = nil, echo: String? = nil) -> String {
    let members =
      [#""state": "ok""#, #""high_water": 1800000000"#]
      + (sentAt.map { [#""sent_at_milliseconds": \#($0)"#] } ?? [])
      + (echo.map { [#""last_exchange": \#($0)"#] } ?? [])
    return #"{\#(prefix), "clock": {\#(members.joined(separator: ", "))}}"#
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
  /// The `issued_at` of the header the body is signed under.
  var issuedAt: Int64
  var refused: String?
  var clock: HeartbeatClock?

  enum CodingKeys: String, CodingKey {
    case name
    case bodyBase64 = "body_base64"
    case issuedAt = "issued_at"
    case refused, clock
  }

  /// Issued at the start until ``issued(at:)`` says otherwise.
  init(_ name: String, _ json: String) {
    self.name = name
    bodyBase64 = Data(json.utf8).base64EncodedString()
    issuedAt = Fleet.start
  }

  /// The case signed under a header issued at `issuedAt`, and what the coordinator takes of it then.
  func issued(at issuedAt: Int64) -> HeartbeatVectorCase {
    var issued = self
    issued.issuedAt = issuedAt
    let taken = Self.taken(of: body, issuedAt: issuedAt)
    issued.refused = taken.refused
    issued.clock = taken.clock
    return issued
  }

  var body: Data { Data(base64Encoded: bodyBase64) ?? Data() }

  var expected: Taken { Taken(refused: refused, clock: clock) }

  /// What the coordinator takes of `body` signed under a header issued at `issuedAt`: refused for strict parsing's
  /// reason first, then for the clock's rules.
  static func taken(of body: Data, issuedAt: Int64) -> Taken {
    switch Result(catching: { () throws(StrictJSONBodyError) in
      try StrictJSONBody.decode(HeartbeatBody.self, from: body)
    }) {
    case .success(let decoded):
      switch Result(catching: { () throws(JobBodyError) in try decoded.clock.validated(issuedAt: issuedAt) })
      {
      case .success: return Taken(refused: nil, clock: decoded.clock)
      case .failure(let error): return Taken(refused: error.reason, clock: nil)
      }
    case .failure(let error):
      return Taken(refused: error.rawValue, clock: nil)
    }
  }
}

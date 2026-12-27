import CerebryteClient
import CerebryteEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteDeviceEnrollment
@testable import cerebryte

// `cerebryte enroll` (docs/cli.md, "enroll"): the operator device's ceremony from a bundle on standard input or in
// an owner-only file, the words printed to compare, and the client left enrolled.

extension Tag {
  /// Needs this Mac's Secure Enclave. Opt in with `CEREBRYTE_HARDWARE_TESTS=1`; never run in CI.
  @Tag static var hardware: Self
}

/// Hardware tests run only when asked for, on a Mac with a Secure Enclave. Their keys have no access condition, so
/// no prompt appears, and are kept only as blobs in a temporary directory.
private let hardwareTestsEnabled =
  ProcessInfo.processInfo.environment["CEREBRYTE_HARDWARE_TESTS"] == "1" && HardwareNodeKey.isAvailable

/// The coordinator's enrollment operations and directory, in memory; it carries no session.
private final class EnrollmentCoordinator: SessionCarrier, EnrollmentTransport {
  /// A call the device makes once its request is kept.
  enum Call { case authority, request, response, directory }

  struct State {
    var authority: (key: Data, prekey: Data)?
    var envelopes: [Data] = []
    var responses: [UUID: Data] = [:]
    var rosters: [Data] = []
    /// Refuses every request with this reason.
    var refusesRequests: String?
    /// Answers these calls as a coordinator that cannot be reached.
    var unreachable: Set<Call> = []
    /// Refuses every read of a response with this problem.
    var refusesResponses: CoordinatorProblem?
    /// The clock the authority's answer is timed by, this far ahead of it, in milliseconds, and the client's
    /// monotonic clock, moved on by how long the answer takes to come back.
    var clock: ManualClock?
    var clockAheadMilliseconds: Int64 = 0
    var monotonic: ManualSleepClock?
    var answerTakes: Duration = .zero
  }

  let state = Mutex(State())

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer {
    state.withLock { state in
      switch call {
      case .authority where state.unreachable.contains(.authority): return .unreachable
      case .authority:
        guard let authority = state.authority else {
          return .refused(CoordinatorProblem(status: 404, reason: "not_found"))
        }
        let received = state.clock.map { wholeMilliseconds($0.now()) + state.clockAheadMilliseconds }
        state.monotonic?.advance(by: state.answerTakes)
        return .authority(
          identityKey: authority.key, prekey: authority.prekey,
          clock: received.map { CoordinatorTimes(receivedAt: $0, repliedAt: $0) })
      case .request where state.unreachable.contains(.request): return .unreachable
      case .response where state.unreachable.contains(.response): return .unreachable
      case .directory where state.unreachable.contains(.directory): return .unreachable
      case .response where state.refusesResponses != nil:
        return .refused(state.refusesResponses ?? CoordinatorProblem(status: 500, reason: "internal"))
      case .request(let envelope):
        if let reason = state.refusesRequests {
          return .refused(CoordinatorProblem(status: 403, reason: reason))
        }
        state.envelopes.append(envelope)
        return .received
      case .response(let requestID):
        if let response = state.responses[requestID] { return .response(response) }
        return .waiting
      case .directory(let request):
        let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
        return .rosters(
          DeliveredRosters(
            rosters: Array(state.rosters.dropFirst(Int(after))), rosterVersion: UInt64(state.rosters.count),
            checkpoint: nil))
      }
    }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> { throw NoSession() }
  func responder() async throws -> CarrierAnswer<ResponderHint> { throw NoSession() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { throw NoSession() }
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { throw NoSession() }

  struct NoSession: Error {}
}

/// A client state directory that does not exist yet, under an owner-only one, and a coordinator serving the
/// authority's prekey and the genesis roster.
private final class Enrolling: @unchecked Sendable {
  static let id = "laptop-5"
  /// What `enroll` says on standard error before it sends to `address`, for `reason`.
  static func sendingTo(_ address: String, _ reason: String) -> String {
    "cerebryte: coordinator: sending to \(address), \(reason)\n"
  }

  /// The line `enroll` ends with once enrolled, under a grant that supersedes no marked identity.
  static let enrolled =
    "Enrolled as laptop-5, an operator device, at roster version 2, with relay marks: none."

  /// What `enroll` says on standard error before it sends to the address a bundle names by default.
  static let sendingToTheBundlesAddress =
    "cerebryte: coordinator: sending to http://127.0.0.1:23732, the address the bundle names\n"

  let fleet: Fleet
  let scene: EnrollmentScene
  let parent: TemporaryDirectory
  let coordinator = EnrollmentCoordinator()
  let grant: EnrollmentGrant
  let bundle: EnrollmentBundle
  /// The rosters the token is issued and approved under, which the coordinator serves.
  let chain: [VerifiedRoster]
  /// The client's monotonic clock, which the read of the authority is timed on.
  let monotonic = ManualSleepClock()
  /// Each address a command connected to, with what it had written to standard error by then.
  let connections = Mutex<[(address: String, error: String)]>([])

  /// - Parameters:
  ///   - scoped: whether the grant is held to the `routine` tier, below the ceiling.
  ///   - addressHint: the coordinator's address the bundle carries.
  ///   - superseding: the identity the grant supersedes.
  ///   - marks: relay marks a second roster, naming a relay, gives identities before the token is issued.
  init(
    scoped: Bool = true, addressHint: String = "127.0.0.1:23732", superseding: String? = nil,
    marks: [String: [RelayUse]]? = nil
  ) throws {
    grant = EnrollmentGrant(
      kind: .operatorDevice, id: Enrolling.id, owner: "operator", deviceClass: "laptop",
      bindings: [
        RoleBinding(
          role: "operator-submit", scope: scoped ? GrantScope(tiers: ["routine"]) : nil, expires: nil)
      ], supersedes: superseding)
    let fleet = try Fleet(trust: .development)
    self.fleet = fleet
    chain =
      try [fleet.roster]
      + (marks.map { [try fleet.relayRoster(after: fleet.roster, marks: $0)] } ?? [])
    scene = try EnrollmentScene(fleet: fleet)
    parent = try TemporaryDirectory()
    bundle = try scene.authority.issue(grant, addressHint: addressHint, chain: chain)
    let served = (key: scene.authorityKey.rawRepresentation, prekey: scene.prekeyObject)
    let rosters = chain.map(\.encoded)
    let clock = fleet.clock
    let monotonic = monotonic
    coordinator.state.withLock {
      $0.authority = served
      $0.rosters = rosters
      $0.clock = clock
      $0.monotonic = monotonic
    }
  }

  var state: String { parent.file("client") }

  func environment(
    _ terminal: TestTerminal, sleeper: any Clock<Duration> = ContinuousClock()
  ) -> cerebryte.Environment {
    let coordinator = coordinator
    var environment = cerebryte.Environment(
      terminal: terminal, variables: [:], homeDirectory: parent.path, wallClock: fleet.clock,
      sleeper: sleeper, pollInterval: .milliseconds(10),
      connect: { address, _ in
        self.connections.withLock { $0.append((address.url.absoluteString, terminal.error)) }
        return coordinator
      })
    environment.monotonic = monotonic
    return environment
  }

  func run(
    _ arguments: [String], input: [String] = [], terminal: TestTerminal? = nil,
    sleeper: any Clock<Duration> = ContinuousClock()
  ) async -> Ran {
    let terminal = terminal ?? TestTerminal(input: input)
    let status = await Cerebryte.run(
      arguments + ["--state-directory", state], in: environment(terminal, sleeper: sleeper))
    return Ran(status: status, output: terminal.output, error: terminal.error)
  }

  /// Runs `enroll` with the bundle and stops it at its first wait, for the answer once the coordinator holds
  /// the request, as an operator stops it while it waits: the enrollment is left under way, to resume.
  func startAndStop() async -> Ran {
    await run(
      ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [bundle.line],
      sleeper: StoppedClock())
  }

  /// The file the coordinator address is kept in with the request.
  var keptAddress: String { "\(state)/\(EnrollmentFiles.coordinatorName)" }

  /// The id of the request kept, as the kept address's file writes it.
  var requestID: String {
    get throws {
      let saved = try #require(try EnrollmentFiles(stateDirectory: state).request())
      return try PendingEnrollment(restoring: saved).requestID.uuidString
    }
  }

  /// Puts `contents`, with `REQUEST_ID`, if there, standing for the id of the request kept, in place of the
  /// address kept with the request.
  func keep(_ contents: String) throws {
    #expect(unlink(keptAddress) == 0 || errno == ENOENT)
    let bound =
      contents.contains("REQUEST_ID")
      ? contents.replacingOccurrences(of: "REQUEST_ID", with: try requestID) : contents
    try OwnerOnlyPath.writeNew(keptAddress, contents: Data(bound.utf8))
  }

  /// The address kept for the request kept, if any.
  var kept: String? {
    get throws { try EnrollmentFiles(stateDirectory: state).coordinatorAddress() }
  }

  /// Runs `arguments` while approving the request the command sends, if it sends one. The approval ends with the
  /// command, so one that stops waits for nothing, and a failure of the approval ends the command and the test.
  func runApproving(_ arguments: [String], input: [String]) async throws -> Ran {
    try await withThrowingTaskGroup(of: Ran?.self) { group in
      group.addTask { await self.run(arguments, input: input) }
      group.addTask {
        _ = try await self.approveWhenReceived()
        return nil
      }
      var ran: Ran?
      while ran == nil, let finished = try await group.next() { ran = finished }
      group.cancelAll()
      return try #require(ran)
    }
  }

  /// Approves the request once the coordinator holds it, with the words the device computed; answers them.
  func approveWhenReceived() async throws -> [String] {
    while true {
      if let envelope = coordinator.state.withLock({ $0.envelopes.last }) {
        let pending = try scene.authority.receive(envelope, chain: chain)
        let saved = try #require(try EnrollmentFiles(stateDirectory: state).request())
        let words = try PendingEnrollment(restoring: saved).fingerprint
        let approval = try scene.authority.approve(
          pending.requestID, typedWords: words.typedWords.joined(separator: " "), grant: grant,
          chain: chain)
        let roster = approval.roster.encoded
        let response = approval.response
        coordinator.state.withLock {
          $0.rosters.append(roster)
          $0.responses[pending.requestID] = response
        }
        return words.words
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

/// A clock whose every sleep is stopped, as by Ctrl-C.
private struct StoppedClock: Clock {
  var now: ContinuousClock.Instant { .now }
  var minimumResolution: Duration { .zero }
  func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
    throw CancellationError()
  }
}

@Test(.timeLimit(.minutes(1)))
func enrollPrintsTheWordsAndLeavesTheClientEnrolled() async throws {
  let enrolling = try Enrolling()
  async let approved = enrolling.approveWhenReceived()
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [enrolling.bundle.line])
  let words = try await approved
  #expect(ran.status == 0)
  let lines = ran.output.split(separator: "\n").map(String.init)
  #expect(lines.first?.hasPrefix("Request ") == true)
  #expect(
    lines.first?.hasSuffix(" is waiting for approval. Compare these words with the authority's:") == true)
  #expect(lines.contains("  " + words.chunked3.joined(separator: "   ")))
  #expect(lines.contains("If the first six match, type the last six at the authority to approve."))
  #expect(lines.last == Enrolling.enrolled)
  #expect(try enrolling.parent.mode(of: enrolling.state) == 0o700)
  #expect(try NodeKey.storage(in: enrolling.state) == .software)

  let again = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id], input: [enrolling.bundle.line])
  #expect(again.status == 4)
  #expect(again.error.hasPrefix("cerebryte: already_enrolled: "))
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 4)
  #expect(resumed.error.hasPrefix("cerebryte: already_enrolled: "))
}

@Test(.timeLimit(.minutes(1)))
func enrollPrintsJSONLines() async throws {
  let enrolling = try Enrolling()
  async let approved = enrolling.approveWhenReceived()
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key", "--json"],
    input: [enrolling.bundle.line])
  let words = try await approved
  #expect(ran.status == 0)
  #expect(
    ran.error
      == #"{"coordinator":"http://127.0.0.1:23732","coordinator_source":"bundle"}"# + "\n"
      + #"{"clock_offset_bound_milliseconds":1,"clock_offset_limit_milliseconds":5000,"clock_offset_milliseconds":0}"#
      + "\n")
  let lines = ran.output.split(separator: "\n").map { Data($0.utf8) }
  try #require(lines.count == 2)
  let request = try #require(try JSONSerialization.jsonObject(with: lines[0]) as? [String: Any])
  #expect((request["words"] as? [[String]])?.flatMap { $0 } == words)
  #expect((request["request_id"] as? String)?.count == 36)
  let enrolled = try #require(try JSONSerialization.jsonObject(with: lines[1]) as? [String: Any])
  #expect(enrolled["identity_id"] as? String == Enrolling.id)
  #expect(enrolled["roster_version"] as? Int == 2)
  #expect(enrolled["relay"] as? [String] == [])
}

/// The bundle carries no relay mark: `enroll` says the marks the roster it adopts gives the device, here those of
/// the identity its grant supersedes, not those of another marked identity, as text and as JSON (issue #215).
@Test(.timeLimit(.minutes(1)))
func enrollSaysTheRelayMarksTheAdoptedRosterGivesIt() async throws {
  for json in [false, true] {
    let enrolling = try Enrolling(
      superseding: Fleet.laptop, marks: [Fleet.mac: [.push], Fleet.laptop: [.client]])
    let ran = try await enrolling.runApproving(
      ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"] + (json ? ["--json"] : []),
      input: [enrolling.bundle.line])
    #expect(ran.status == 0)
    let last = try #require(ran.output.split(separator: "\n").last.map(String.init))
    if json {
      let enrolled = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
      #expect(enrolled["relay"] as? [String] == ["client"])
      #expect(enrolled["roster_version"] as? Int == 3)
    } else {
      #expect(
        last == "Enrolled as laptop-5, an operator device, at roster version 3, with relay marks: client.")
    }
  }
}

/// `enroll` says how far the coordinator's clock is from this Mac's, from its answer to the authority read, on
/// standard error; certainly further than `--clock-offset-limit-seconds`, it stops there, having sent nothing, so
/// the same bundle enrolls once the clock is set right.
@Test(.timeLimit(.minutes(1)))
func enrollSaysTheClockOffsetAndStopsBeyondItsLimitHavingSentNothing() async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.clockAheadMilliseconds = 6_000 }
  let stopped = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [enrolling.bundle.line])
  #expect(stopped.status == 1)
  #expect(
    stopped.error.split(separator: "\n").map(String.init).suffix(2) == [
      "cerebryte: clock_offset: the coordinator's clock is 6000 ms from this one (bound 1 ms, limit 5000 ms)",
      "cerebryte: refused: clock_offset_exceeded; nothing was sent: set this Mac's clock right, then enroll "
        + "again with the same bundle",
    ])
  #expect(stopped.output.isEmpty)
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })

  let ran = try await enrolling.runApproving(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key", "--clock-offset-limit-seconds", "7"],
    input: [enrolling.bundle.line])
  #expect(ran.status == 0)
  #expect(
    ran.error
      == Enrolling.sendingToTheBundlesAddress
      + "cerebryte: clock_offset: the coordinator's clock is 6000 ms from this one (bound 1 ms, limit "
      + "7000 ms)\n")
  #expect(ran.output.hasSuffix(Enrolling.enrolled + "\n"))
}

/// `enroll` stops only when the offset is certainly further than its limit: a midpoint past it, from an answer slow
/// in coming, stops nothing, and of the coordinator 5001 ms or 5000 ms ahead or behind, only the first stops.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (8_000, 4, "6000", "2001", true), (5_001, 0, "5001", "1", false), (-5_001, 0, "-5001", "1", false),
    (5_000, 0, "5000", "1", true), (-5_000, 0, "-5000", "1", true),
  ] as [(Int64, Int64, String, String, Bool)])
func enrollStopsOnlyWhenTheOffsetIsCertainlyBeyondItsLimit(
  ahead: Int64, takes: Int64, offset: String, bound: String, sends: Bool
) async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock {
    $0.clockAheadMilliseconds = ahead
    $0.answerTakes = .seconds(takes)
  }
  let arguments = ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"]
  let line =
    "cerebryte: clock_offset: the coordinator's clock is \(offset) ms from this one (bound \(bound) ms, limit "
    + "5000 ms)"
  let ran = try await enrolling.runApproving(arguments, input: [enrolling.bundle.line])
  #expect(ran.status == (sends ? 0 : 1))
  if sends {
    #expect(ran.error == Enrolling.sendingToTheBundlesAddress + line + "\n")
  } else {
    #expect(ran.error.split(separator: "\n").map(String.init).suffix(2).first == line)
    #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["1", "121"])
func theClockOffsetLimitOfEnrollIsRefusedOutsideItsRange(limit: String) async throws {
  let enrolling = try Enrolling()
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--clock-offset-limit-seconds", limit],
    input: [enrolling.bundle.line])
  #expect(ran.status == 2)
  #expect(ran.error.contains("--clock-offset-limit-seconds must be 2 to 120."))
  #expect(!FileManager.default.fileExists(atPath: enrolling.state))
}

@Test(.timeLimit(.minutes(1)))
func anEnrollmentTheCoordinatorRefusesEndsWithItsReason() async throws {
  let enrolling = try Enrolling()
  enrolling.coordinator.state.withLock { $0.refusesRequests = "token_spent" }
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [enrolling.bundle.line])
  #expect(ran.status == 1)
  #expect(ran.error.hasSuffix("cerebryte: refused: token_spent\n"))
  #expect(!ran.output.contains("Enrolled"))
  #expect(!FileManager.default.fileExists(atPath: enrolling.keptAddress))
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 2)
  #expect(resumed.error.hasPrefix("cerebryte: no enrollment is under way in "))
}

/// By default the identity key is made in the Secure Enclave; confirmed at the console, a grant above the ceiling is
/// approved.
@Test(.timeLimit(.minutes(1)), .tags(.hardware), .enabled(if: hardwareTestsEnabled))
func enrollMakesTheKeyInTheSecureEnclaveByDefault() async throws {
  let enrolling = try Enrolling(scoped: false)
  async let approved = enrolling.approveWhenReceived()
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--confirmed-at-console"],
    input: [enrolling.bundle.line])
  _ = try await approved
  #expect(ran.status == 0)
  #expect(ran.output.hasSuffix(Enrolling.enrolled + "\n"))
  #expect(try NodeKey.storage(in: enrolling.state) == .hardware)
}

/// The bundle holds a single-use token: never a value on the command line, which other users can see; a file
/// holding it must be the user's own.
@Test(.timeLimit(.minutes(1)))
func theBundleComesFromStandardInputOrAnOwnerOnlyFile() async throws {
  let enrolling = try Enrolling()
  let file = enrolling.parent.file("bundle")
  #expect(FileManager.default.createFile(atPath: file, contents: Data((enrolling.bundle.line + "\n").utf8)))
  #expect(chmod(file, 0o644) == 0)
  let shared = await enrolling.run(["enroll", "--bundle", file, "--id", Enrolling.id, "--software-key"])
  #expect(shared.status == 2)
  #expect(shared.error.hasPrefix("cerebryte: the bundle file \(file) is not an owner-only file"))
  #expect(!FileManager.default.fileExists(atPath: enrolling.state))

  #expect(chmod(file, 0o600) == 0)
  async let approved = enrolling.approveWhenReceived()
  let ran = await enrolling.run(["enroll", "--bundle", file, "--id", Enrolling.id, "--software-key"])
  _ = try await approved
  #expect(ran.status == 0)
  #expect(ran.output.hasSuffix(Enrolling.enrolled + "\n"))
  #expect(try enrolling.parent.mode(of: enrolling.state) == 0o700)
}

@Test(.timeLimit(.minutes(1)))
func anEnrollmentNeedsABundleAndTheIDItGrants() async throws {
  let enrolling = try Enrolling()
  let noID = await enrolling.run(["enroll", "--bundle", "-"], input: [enrolling.bundle.line])
  #expect(noID.status == 2)
  let stray = await enrolling.run(["enroll", "--software-key"])
  #expect(stray.status == 2)
  let garbage = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id], input: ["not a bundle"])
  #expect(garbage.status == 2)
  #expect(garbage.error.hasPrefix("cerebryte: the bundle is refused: "))
  let nothing = await enrolling.run(["enroll"])
  #expect(nothing.status == 2)
  #expect(nothing.error.hasPrefix("cerebryte: no enrollment is under way in "))
  // Nothing is created for a bundle that does not parse, or with no enrollment to resume.
  #expect(!FileManager.default.fileExists(atPath: enrolling.state))
}

/// Without `--coordinator`, `enroll` sends to the address the bundle names, as an `http` URL when the address has no
/// scheme, and says where on standard error before it sends anything.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("192.0.2.10:23732", "http://192.0.2.10:23732"), ("http://192.0.2.10:23732", "http://192.0.2.10:23732"),
    ("[2001:db8::10]:7600", "http://[2001:db8::10]:7600"), ("127.0.0.1:23732", "http://127.0.0.1:23732"),
  ])
func enrollSendsToTheAddressTheBundleNames(hint: String, address: String) async throws {
  let enrolling = try Enrolling(addressHint: hint)
  let ran = try await enrolling.runApproving(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [enrolling.bundle.line])
  #expect(ran.status == 0)
  let said = "cerebryte: coordinator: sending to \(address), the address the bundle names\n"
  #expect(ran.error.hasPrefix(said))
  let connections = enrolling.connections.withLock { $0 }
  #expect(connections.map(\.address) == [address])
  #expect(connections.first?.error == said)
}

/// `--coordinator` wins over the bundle's address, which is then not checked, even when it names the default.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("192.0.2.10:23732", "http://127.0.0.1:4000"), ("192.0.2.10:23732", "http://127.0.0.1:23732"),
    ("coordinator.example:23732", "http://127.0.0.1:4000"),
  ])
func anExplicitCoordinatorWinsOverTheBundlesAddress(hint: String, coordinator: String) async throws {
  let enrolling = try Enrolling(addressHint: hint)
  let ran = try await enrolling.runApproving(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key", "--coordinator", coordinator],
    input: [enrolling.bundle.line])
  #expect(ran.status == 0)
  #expect(ran.error.hasPrefix("cerebryte: coordinator: sending to \(coordinator), as --coordinator gives\n"))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == [coordinator])
}

/// A bundle address that is not an IP address literal, as `--coordinator` takes, refuses the enrollment as a usage
/// error: nothing is sent and nothing is created.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      "coordinator.example:23732",
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: coordinator.example "
        + "is not one (names, localhost among them, are refused)"
    ),
    (
      "localhost:23732",
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: localhost is not "
        + "one (names, localhost among them, are refused)"
    ),
    (
      "127.1:23732",
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: 127.1 is not one "
        + "(names, localhost among them, are refused)"
    ),
    (
      "0.0.0.0:23732",
      "the coordinator must be named by the address of one host: 0.0.0.0 is an unspecified, multicast, broadcast "
        + "or IPv4-mapped address"
    ),
    ("https://192.0.2.10:23732", "the coordinator address must be an http:// URL"),
    ("192.0.2.10:23732/api", "the coordinator address must be only a scheme, a host and a port"),
    ("192.0.2.10:0", "the coordinator's port must be 1 to 65535"),
  ] as [(String, String)])
func aBundleAddressThatIsNotAnAddressLiteralRefusesTheEnrollment(hint: String, reason: String) async throws {
  let enrolling = try Enrolling(addressHint: hint)
  let ran = await enrolling.run(
    ["enroll", "--bundle", "-", "--id", Enrolling.id, "--software-key"], input: [enrolling.bundle.line])
  #expect(ran.status == 2)
  #expect(
    ran.error
      == "cerebryte: the bundle's coordinator address, \(hint), is refused: \(reason); nothing was sent: give "
      + "the coordinator's address with --coordinator\n")
  #expect(ran.output.isEmpty)
  #expect(enrolling.connections.withLock { $0.isEmpty })
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.isEmpty })
  #expect(!FileManager.default.fileExists(atPath: enrolling.state))
}

/// The coordinator address `enroll` sends the request to is kept with it, owner-only. Resumed without `--bundle`
/// or `--coordinator`, `enroll` sends there again, and says so, in text or JSON.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("192.0.2.10:23732", "http://192.0.2.10:23732", false),
    ("[2001:db8::10]:7600", "http://[2001:db8::10]:7600", true),
  ])
func aResumedEnrollmentSendsToTheAddressKeptWithItsRequest(
  hint: String, address: String, json: Bool
) async throws {
  let enrolling = try Enrolling(addressHint: hint)
  let stopped = await enrolling.startAndStop()
  #expect(stopped.status == 4)
  #expect(stopped.error.contains("enrollment_stopped"))
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  #expect(try enrolling.parent.mode(of: enrolling.keptAddress) == 0o600)
  #expect(try EnrollmentFiles(stateDirectory: enrolling.state).coordinatorAddress() == address)

  enrolling.connections.withLock { $0.removeAll() }
  let resumed = try await enrolling.runApproving(["enroll"] + (json ? ["--json"] : []), input: [])
  #expect(resumed.status == 0)
  let said =
    json
    ? #"{"coordinator":"\#(address)","coordinator_source":"saved"}"# + "\n"
    : "cerebryte: coordinator: sending to \(address), the address saved with the request\n"
  #expect(resumed.error.hasPrefix(said))
  let connections = enrolling.connections.withLock { $0 }
  #expect(connections.map(\.address) == [address])
  #expect(connections.first?.error == said)
  #expect(!FileManager.default.fileExists(atPath: enrolling.keptAddress))
}

/// `--coordinator` wins over the address kept with the request, which is then not read: even one that is
/// refused, or a file that is not the enrollment's, stops nothing.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    nil, #"{"coordinator":"http://localhost:23732","request_id":"REQUEST_ID"}"#, "not an address",
  ] as [String?])
func anExplicitCoordinatorWinsOverTheAddressKeptWithTheRequest(kept: String?) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  if let kept { try enrolling.keep(kept) }
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = try await enrolling.runApproving(
    ["enroll", "--coordinator", "http://127.0.0.1:4000"], input: [])
  #expect(resumed.status == 0)
  let said = "cerebryte: coordinator: sending to http://127.0.0.1:4000, as --coordinator gives\n"
  #expect(resumed.error.hasPrefix(said))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == ["http://127.0.0.1:4000"])
  #expect(resumed.output.hasSuffix(Enrolling.enrolled + "\n"))
}

/// The address kept with the request is checked again as `--coordinator` is: one it would refuse stops the
/// resumed enrollment as a usage error, with nothing sent, and leaves it under way to resume with
/// `--coordinator`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      "http://localhost:23732",
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: localhost is not "
        + "one (names, localhost among them, are refused)"
    ),
    ("192.0.2.10:23732", "the coordinator address must be an http:// URL"),
    ("https://192.0.2.10:23732", "the coordinator address must be an http:// URL"),
    (
      "http://0.0.0.0:23732",
      "the coordinator must be named by the address of one host: 0.0.0.0 is an unspecified, multicast, broadcast "
        + "or IPv4-mapped address"
    ),
    ("http://192.0.2.10:23732/api", "the coordinator address must be only a scheme, a host and a port"),
  ])
func aKeptAddressThatIsRefusedStopsTheResumedEnrollment(address: String, reason: String) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  try enrolling.keep(#"{"coordinator":"\#(address)","request_id":"REQUEST_ID"}"#)
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 2)
  #expect(
    resumed.error
      == "cerebryte: the coordinator address saved with the request, \(address), is refused: \(reason); "
      + "nothing was sent: give the coordinator's address with --coordinator\n")
  #expect(resumed.output.isEmpty)
  #expect(enrolling.connections.withLock { $0.isEmpty })
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
  #expect(try EnrollmentFiles(stateDirectory: enrolling.state).request() != nil)
}

/// A file in place of the kept address that the enrollment did not write stops the resumed enrollment in the
/// same way, with nothing sent.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "not json", #"{"coordinator":"http://192.0.2.10:23732","port":1,"request_id":"REQUEST_ID"}"#,
    #"{"address":"http://192.0.2.10:23732","request_id":"REQUEST_ID"}"#,
    #"{"coordinator":"http://192.0.2.10:23732"}"#,
    #"{"coordinator":"http://192.0.2.10:23732","request_id":"1"}"#,
  ])
func aKeptAddressFileThatIsNotTheEnrollmentsStopsTheResumedEnrollment(contents: String) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  try enrolling.keep(contents)
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 2)
  #expect(
    resumed.error
      == "cerebryte: the coordinator address saved with the request is refused: \(enrolling.keptAddress) is "
      + "not a file this device's enrollment wrote; nothing was sent: give the coordinator's address with "
      + "--coordinator\n")
  #expect(enrolling.connections.withLock { $0.isEmpty })
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
}

/// The kept address is read only from an owner-only file of this user's: one open to others, or a symbolic link
/// to one that would pass, stops the resumed enrollment as a local failure, with nothing sent.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aKeptAddressFileThatIsNotOwnerOnlyStopsTheResumedEnrollment(linked: Bool) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  if linked {
    let elsewhere = enrolling.parent.file("elsewhere.json")
    let contents = try #require(FileManager.default.contents(atPath: enrolling.keptAddress))
    try OwnerOnlyPath.writeNew(elsewhere, contents: contents)
    #expect(unlink(enrolling.keptAddress) == 0)
    #expect(symlink(elsewhere, enrolling.keptAddress) == 0)
  } else {
    #expect(chmod(enrolling.keptAddress, 0o644) == 0)
  }
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 4)
  #expect(resumed.error.hasPrefix("cerebryte: state_directory_unusable: "))
  #expect(enrolling.connections.withLock { $0.isEmpty })
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == 1)
}

/// An address kept for another request is not the pending request's: resumed without `--coordinator`, the
/// enrollment sends to the default, and leaves the file as it is.
@Test(.timeLimit(.minutes(1)))
func anAddressKeptForAnotherRequestIsNotUsed() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  let other = UUID().uuidString
  try enrolling.keep(#"{"coordinator":"http://192.0.2.10:23732","request_id":"\#(other)"}"#)
  let before = FileManager.default.contents(atPath: enrolling.keptAddress)
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = await enrolling.run(["enroll"], sleeper: StoppedClock())
  #expect(resumed.status == 4)
  #expect(resumed.error.hasPrefix("cerebryte: coordinator: sending to http://127.0.0.1:23732, the default\n"))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == ["http://127.0.0.1:23732"])
  #expect(FileManager.default.contents(atPath: enrolling.keptAddress) == before)
}

/// How a coordinator given with `--coordinator` shows it holds the request: taking it, answering that no response
/// has come, or answering with the response.
enum RequestHeld: CaseIterable, Sendable { case received, waiting, response }

/// A coordinator given with `--coordinator` that holds the request or answers it replaces the address kept, which
/// a resume without `--coordinator` then sends to.
@Test(.timeLimit(.minutes(1)), arguments: RequestHeld.allCases)
func aGivenCoordinatorThatHoldsTheRequestReplacesTheAddressKept(answer: RequestHeld) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  if answer == .received { enrolling.coordinator.state.withLock { $0.unreachable = [.request] } }
  _ = await enrolling.startAndStop()
  #expect(enrolling.coordinator.state.withLock { $0.envelopes.count } == (answer == .received ? 0 : 1))
  #expect(try enrolling.kept == "http://192.0.2.10:23732")
  // Each answer alone replaces it: after the request is taken, the response is not read.
  let unreachable: [RequestHeld: Set<EnrollmentCoordinator.Call>] = [
    .received: [.response], .waiting: [], .response: [.directory],
  ]
  enrolling.coordinator.state.withLock { $0.unreachable = unreachable[answer] ?? [] }
  if answer == .response { _ = try await enrolling.approveWhenReceived() }

  let given = await enrolling.run(
    ["enroll", "--coordinator", "http://127.0.0.1:4000"], sleeper: StoppedClock())
  #expect(given.status == 4)
  #expect(given.error.contains("enrollment_stopped"))
  #expect(try enrolling.kept == "http://127.0.0.1:4000")
  #expect(try enrolling.parent.mode(of: enrolling.keptAddress) == 0o600)

  enrolling.coordinator.state.withLock { $0.unreachable = [] }
  enrolling.connections.withLock { $0.removeAll() }
  let resumed =
    answer == .response
    ? await enrolling.run(["enroll"]) : try await enrolling.runApproving(["enroll"], input: [])
  #expect(resumed.status == 0)
  #expect(
    resumed.error.hasPrefix(
      "cerebryte: coordinator: sending to http://127.0.0.1:4000, the address saved with the request\n"))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == ["http://127.0.0.1:4000"])
}

/// A coordinator given with `--coordinator` that cannot be reached, or fails, shows nothing of the request: the
/// address kept stays.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aGivenCoordinatorThatDoesNotAnswerLeavesTheAddressKept(fails: Bool) async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  enrolling.coordinator.state.withLock {
    if fails {
      $0.refusesResponses = CoordinatorProblem(status: 503, reason: "coordinator_unavailable")
    } else {
      $0.unreachable = [.response]
    }
  }
  let given = await enrolling.run(
    ["enroll", "--coordinator", "http://127.0.0.1:4000"], sleeper: StoppedClock())
  #expect(given.status == 4)
  #expect(given.error.contains("enrollment_stopped"))
  #expect(try enrolling.kept == "http://192.0.2.10:23732")
}

/// A coordinator given with `--coordinator` that does not hold the request ends the enrollment as
/// `request_not_held`, and the address kept goes with it.
@Test(.timeLimit(.minutes(1)))
func aGivenCoordinatorThatDoesNotHoldTheRequestEndsTheEnrollment() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  enrolling.coordinator.state.withLock {
    $0.refusesResponses = CoordinatorProblem(status: 404, reason: "not_found")
  }
  let given = await enrolling.run(
    ["enroll", "--coordinator", "http://127.0.0.1:4000"], sleeper: StoppedClock())
  #expect(given.status == 1)
  #expect(given.error.hasSuffix("cerebryte: refused: request_not_held\n"))
  #expect(!FileManager.default.fileExists(atPath: enrolling.keptAddress))
}

/// Stopped before its request was saved, as while the coordinator the bundle names cannot be reached, the
/// enrollment resumed without `--coordinator` sends to the address the handed-over bundle names, not the default.
@Test(.timeLimit(.minutes(1)))
func aResumeStoppedBeforeTheRequestIsSavedSendsToTheBundlesAddress() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  enrolling.coordinator.state.withLock { $0.unreachable = [.authority] }
  let stopped = await enrolling.startAndStop()
  #expect(stopped.status == 4)
  #expect(try EnrollmentFiles(stateDirectory: enrolling.state).request() == nil)
  #expect(!FileManager.default.fileExists(atPath: enrolling.keptAddress))

  enrolling.coordinator.state.withLock { $0.unreachable = [] }
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = try await enrolling.runApproving(["enroll"], input: [])
  #expect(resumed.status == 0)
  let said = Enrolling.sendingTo("http://192.0.2.10:23732", "the address the bundle names")
  #expect(resumed.error.hasPrefix(said))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == ["http://192.0.2.10:23732"])
}

/// A file in place of the kept address while no request is saved is no address of any request: the resumed
/// enrollment does not read it, and sends to the address the handed-over bundle names.
@Test(.timeLimit(.minutes(1)))
func aKeptAddressFileWithNoRequestSavedIsNotRead() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  enrolling.coordinator.state.withLock { $0.unreachable = [.authority] }
  _ = await enrolling.startAndStop()
  try enrolling.keep("not json")
  enrolling.coordinator.state.withLock { $0.unreachable = [] }
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = try await enrolling.runApproving(["enroll"], input: [])
  #expect(resumed.status == 0)
  let said = Enrolling.sendingTo("http://192.0.2.10:23732", "the address the bundle names")
  #expect(resumed.error.hasPrefix(said))
}

/// The kept address is read only once the state directory is held: an enrollment that cannot hold it stops there,
/// before reading the file, here damaged, that another `enroll` could be replacing.
@Test(.timeLimit(.minutes(1)))
func theKeptAddressIsReadOnlyOnceTheStateDirectoryIsHeld() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  try enrolling.keep("not json")
  let held = try StateDatabase.open(
    ClientDatabase.kind, in: enrolling.state, at: enrolling.fleet.clock.unixSeconds)
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = await enrolling.run(["enroll"])
  #expect(resumed.status == 4)
  #expect(resumed.error.hasPrefix("cerebryte: state_directory_unusable: "))
  #expect(enrolling.connections.withLock { $0.isEmpty })
  _ = held
}

/// A symbolic link in place of the kept address is not replaced by a given coordinator that holds the request:
/// the enrollment stops as the state directory being unusable, and what the link points to is left.
@Test(.timeLimit(.minutes(1)))
func aKeptAddressThatIsASymbolicLinkIsNotReplaced() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  let elsewhere = enrolling.parent.file("elsewhere.json")
  let contents = try #require(FileManager.default.contents(atPath: enrolling.keptAddress))
  try OwnerOnlyPath.writeNew(elsewhere, contents: contents)
  #expect(unlink(enrolling.keptAddress) == 0)
  #expect(symlink(elsewhere, enrolling.keptAddress) == 0)
  let given = await enrolling.run(
    ["enroll", "--coordinator", "http://127.0.0.1:4000"], sleeper: StoppedClock())
  #expect(given.status == 4)
  let said = given.error.split(separator: "\n").last.map(String.init)
  let refusal = StorageError.symbolicLinkInPath(path: enrolling.keptAddress)
  #expect(said == "cerebryte: state_directory_unusable: \(refusal)")
  #expect(FileManager.default.contents(atPath: elsewhere) == contents)
}

/// An enrollment under way from before addresses were kept with the request has none: resumed without
/// `--coordinator`, it sends to the default, and says so.
@Test(.timeLimit(.minutes(1)))
func aResumedEnrollmentWithNoAddressKeptSendsToTheDefault() async throws {
  let enrolling = try Enrolling(addressHint: "192.0.2.10:23732")
  _ = await enrolling.startAndStop()
  #expect(unlink(enrolling.keptAddress) == 0)
  enrolling.connections.withLock { $0.removeAll() }
  let resumed = try await enrolling.runApproving(["enroll"], input: [])
  #expect(resumed.status == 0)
  #expect(resumed.error.hasPrefix("cerebryte: coordinator: sending to http://127.0.0.1:23732, the default\n"))
  #expect(enrolling.connections.withLock { $0.map(\.address) } == ["http://127.0.0.1:23732"])
  #expect(resumed.output.hasSuffix(Enrolling.enrolled + "\n"))
}

extension [String] {
  /// In groups of three, each joined by spaces, as the words are shown.
  fileprivate var chunked3: [String] {
    stride(from: 0, to: count, by: 3).map { self[$0..<Swift.min($0 + 3, count)].joined(separator: " ") }
  }
}

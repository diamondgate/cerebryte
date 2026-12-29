import CerebryteCoordinator
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Synchronization
import Testing

@testable import CerebryteClient
@testable import cerebryte

/// What a command wrote, and the lines it may read from standard input.
final class TestTerminal: Terminal {
  private struct State {
    var output = ""
    var error = ""
    var input: [String]
  }

  private let state: Mutex<State>

  init(input: [String] = []) { state = Mutex(State(input: input)) }

  var output: String { state.withLock { $0.output } }
  var error: String { state.withLock { $0.error } }

  func write(_ text: String, to stream: cerebryte.Stream) {
    state.withLock { state in
      switch stream {
      case .output: state.output += text
      case .error: state.error += text
      }
    }
  }

  func readLine() -> String? {
    state.withLock { state in state.input.isEmpty ? nil : state.input.removeFirst() }
  }
}

/// A client's clock `seconds` ahead of `base`.
struct AheadClock: VerifyingClock, SigningClock {
  private let base: ManualClock
  private let seconds: TimeInterval

  init(_ base: ManualClock, by seconds: TimeInterval) {
    self.base = base
    self.seconds = seconds
  }

  func now() -> Date { base.now().addingTimeInterval(seconds) }
}

/// A command's run: its exit status and what it wrote.
struct Ran {
  let status: Int32
  let output: String
  let error: String

  /// The output as JSON.
  var json: [String: Any] {
    get throws { try #require(try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]) }
  }

  /// Each line of standard error, as a JSON object.
  var errorJSON: [[String: Any]] {
    get throws {
      try error.split(separator: "\n").map { line in
        try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
      }
    }
  }
}

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var logLevel: Logger.Level = .trace

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.message.description, event.metadata ?? [:])) }
  }

  /// The metadata of each line logged as `message`, in order.
  func lines(_ message: String) -> [Logger.Metadata] {
    entries.withLock { $0 }.filter { $0.message == message }.map(\.metadata)
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// The test fleet at roster version 3: an enrolled client, ``client``, an operator device with a software key in
/// `operator-submit` and a role that reads the policy and the metrics, and the coordinator's own identity,
/// ``coordinator``. The
/// coordinator holds the rosters, a checkpoint and `mac-1`'s prekey; the client's state directory holds what an
/// enrollment leaves, versions 1 and 2 of the roster, so the client catches up through the directory.
final class CommandScene: @unchecked Sendable {
  static let client = "laptop-2"
  static let coordinator = "coordinator-1"

  let fleet: Fleet
  let state: TemporaryDirectory
  let home: TemporaryDirectory
  let coordinatorKey: SoftwareCompositeSigningKey
  let queue: JobQueue
  /// The queue's database, in memory.
  let coordinatorDatabase: Database
  /// The coordinator's clock: the fleet's unless a test sets it apart.
  let coordinatorClock: ManualClock
  /// The coordinator's clock under a guard that follows it; the queue judges time by it.
  let clockGuard: ClockGuard
  let log = CapturedLog()
  /// The newest roster the coordinator holds.
  let current: Mutex<VerifiedRoster>
  /// What a command times its session handshake on.
  let monotonic: SteppingClock

  /// - Parameter handshakeTakes: how long each session handshake takes, by the command's monotonic clock.
  init(coordinatorClockOffset: TimeInterval = 0, handshakeTakes: Duration = .zero) async throws {
    monotonic = SteppingClock(step: handshakeTakes)
    fleet = try Fleet()
    state = try TemporaryDirectory()
    home = try TemporaryDirectory()
    coordinatorKey = try SoftwareCompositeSigningKey()
    coordinatorClock = ManualClock(Fleet.start)
    coordinatorClock.advance(by: coordinatorClockOffset)
    let clientKey = try NodeKeyFile.create(at: NodeKeyFile.path(in: state.path))
    let enrolled = try Self.enrolled(fleet, client: clientKey, coordinator: coordinatorKey)
    let reading = try fleet.successor(of: enrolled) { document in
      document.roles.append(
        RosterRole(
          name: "policy-reader", builtin: false,
          grants: [
            Grant(permission: "policy.read", scope: GrantScope(), condition: .none),
            Grant(permission: "metrics.read", scope: GrantScope(), condition: .none),
          ]))
      for index in document.identities.indices where document.identities[index].id == Self.client {
        document.identities[index].bindings.append(
          RoleBinding(role: "policy-reader", scope: nil, expires: nil))
      }
    }
    try Self.writeClientState(in: state.path, fleet: fleet, chain: [fleet.roster, enrolled], key: clientKey)
    coordinatorDatabase = try inMemoryCoordinatorDatabase(at: coordinatorClock.unixSeconds)
    clockGuard = try NodeClocks.coordinator(following: coordinatorClock).clockGuard(on: coordinatorDatabase)
    queue = JobQueue(
      database: coordinatorDatabase, roster: RosterHolder(fleet: fleet.fleetTrust),
      clock: clockGuard.clock, sleeper: ManualSleepClock(), metrics: .forTests())
    current = Mutex(reading)
    for roster in [fleet.roster, enrolled, reading] { _ = try await queue.publishRoster(roster.encoded) }
    _ = try await queue.publishCheckpoint(try fleet.checkpoint(of: reading))
    let pinning = try await queue.pinCoordinatorIdentity(
      nodeID: Self.coordinator, publicKey: coordinatorKey.publicKey, requestID: UUID())
    guard case .pinned = pinning else { throw SceneError.notPinned }
    _ = try await queue.publishPrekey(try fleet.publishedPrekey(for: Fleet.mac))
  }

  /// Version 2: the genesis roster with the client and the coordinator added.
  private static func enrolled(
    _ fleet: Fleet, client clientKey: SoftwareCompositeSigningKey,
    coordinator coordinatorKey: SoftwareCompositeSigningKey
  ) throws -> VerifiedRoster {
    try fleet.successor(of: fleet.roster) { document in
      document.identities += [
        RosterIdentity(
          id: Self.client, kind: .operatorDevice, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: clientKey.publicKey.rawRepresentation,
            protection: KeyProtection(mldsa: .software, ecdsa: .software)),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "operator-submit", scope: nil, expires: nil)], status: .active,
          expires: nil),
        RosterIdentity(
          id: Self.coordinator, kind: .node, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: coordinatorKey.publicKey.rawRepresentation,
            protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)], status: .active,
          expires: nil, capacityCaps: Fleet.defaultCaps),
      ]
    }
  }

  /// What an enrollment leaves: the trust file, the chain adopted, the pinned id. The database is closed on
  /// return, as the command opens it itself.
  private static func writeClientState(
    in directory: String, fleet: Fleet, chain: [VerifiedRoster], key: SoftwareCompositeSigningKey
  ) throws {
    let database = try StateDatabase.open(ClientDatabase.kind, in: directory, at: Fleet.start)
    try fleet.writeTrustFile(in: directory)
    let stored = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
      .adopt(sequence: chain.map(\.encoded), onto: nil)
    guard stored.refusal == nil else { throw SceneError.notStored }
    let publicKey = key.publicKey
    try database.withConnection { connection in
      try ClientIdentity.pin(Self.client, publicKey: publicKey, in: connection, at: Fleet.start)
    }
  }

  var clock: ManualClock { fleet.clock }

  func application() throws -> some ApplicationProtocol {
    let key = coordinatorKey
    return try CoordinatorServer.makeApplication(
      queue: queue, clockGuard: clockGuard,
      alerts: AlertSink(metrics: queue.metrics, clock: coordinatorClock, logger: log.logger),
      configuration: .init(port: 0), responderKey: { _ in key }, logger: log.logger)
  }

  /// Publishes the successor of the roster held, with `change` applied, and a checkpoint for it.
  func publish(_ change: (inout RosterDocument) -> Void) async throws {
    let next = try fleet.successor(of: current.withLock { $0 }, change)
    current.withLock { $0 = next }
    _ = try await queue.publishRoster(next.encoded)
    _ = try await queue.publishCheckpoint(try fleet.checkpoint(of: next))
  }

  /// Sets `id`'s status in a new roster.
  func set(_ id: String, to status: IdentityStatus) async throws {
    try await publish { document in
      for index in document.identities.indices where document.identities[index].id == id {
        document.identities[index].status = status
      }
    }
  }

  /// The environment a command runs in, with `terminal`, over `carrier` if given, pausing on `sleeper`.
  func environment(
    _ terminal: TestTerminal, variables: [String: String] = [:],
    carrier: (@Sendable (CoordinatorAddress, Logger) -> any SessionCarrier & EnrollmentTransport)? = nil,
    sleeper: any Clock<Duration> = ContinuousClock(), clock: (any VerifyingClock & SigningClock)? = nil
  ) -> cerebryte.Environment {
    var environment = cerebryte.Environment(
      terminal: terminal, variables: variables, homeDirectory: home.path, wallClock: clock ?? self.clock,
      sleeper: sleeper, pollInterval: .milliseconds(20),
      connect: carrier ?? { address, logger in APICarrier(address: address, logger: logger) },
      // Every open in this process waits behind one waiting for a lock: the 5 s a command waits would hold up the
      // tests running beside one that holds a lock on purpose.
      stateLockWaitMilliseconds: 100)
    environment.monotonic = monotonic
    return environment
  }

  /// Runs `arguments` against the coordinator at `coordinator`, with the client's state directory unless they name
  /// one.
  func run(
    _ arguments: [String], at coordinator: String?, input: [String] = [], variables: [String: String] = [:],
    carrier: (@Sendable (CoordinatorAddress, Logger) -> any SessionCarrier & EnrollmentTransport)? = nil,
    sleeper: any Clock<Duration> = ContinuousClock(), clock: (any VerifyingClock & SigningClock)? = nil
  ) async -> Ran {
    var full = arguments
    if !arguments.contains("--state-directory"), variables[StateDirectory.variable] == nil {
      full += ["--state-directory", state.path]
    }
    if let coordinator, !arguments.contains("--coordinator") { full += ["--coordinator", coordinator] }
    let terminal = TestTerminal(input: input)
    let status = await Cerebryte.run(
      full,
      in: environment(terminal, variables: variables, carrier: carrier, sleeper: sleeper, clock: clock))
    return Ran(status: status, output: terminal.output, error: terminal.error)
  }

  /// Acts as `mac-1`'s worker on the oldest job it is offered: heartbeat, claim and start.
  func start() async throws -> (jobID: String, attempt: Int64) {
    _ = try await queue.heartbeat(try fleet.heartbeat(by: Fleet.mac))
    await queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    guard case .offer(let offer) = try await queue.claim(try fleet.claim(by: Fleet.mac)) else {
      throw SceneError.noOffer
    }
    _ = try await queue.start(
      try fleet.start(offer.jobID, attempt: offer.attempt, by: Fleet.mac), jobID: offer.jobID,
      attempt: offer.attempt)
    return (offer.jobID, offer.attempt)
  }

  /// As ``start()``, then reports `outcome`.
  @discardableResult
  func work(outcome: Outcome = .succeeded, exitCode: Int64? = 0) async throws -> (
    jobID: String, attempt: Int64
  ) {
    let offer = try await start()
    _ = try await queue.report(
      try fleet.result(
        offer.jobID, attempt: offer.attempt, outcome: outcome, by: Fleet.mac, exitCode: exitCode),
      jobID: offer.jobID, attempt: offer.attempt)
    return offer
  }
}

enum SceneError: Error {
  case notPinned, notStored, noOffer, localhostUnresolved
}

/// Runs `body` with the address of the scene's coordinator, listening on a loopback port. The test server binds
/// `localhost`, which is either loopback address.
func serving(_ scene: CommandScene, _ body: @Sendable (String) async throws -> Void) async throws {
  try await serving(try scene.application(), body)
}

/// A monotonic clock that moves on by `step` at each read after the first, so what it times from one read to the
/// next takes `step`, however long it really took: a session handshake, read as it starts and as it checks the
/// accept, takes `step`. A sleep moves it to the deadline.
///
/// That sleep returns at once, so the deadline a client holds a `close` before its next hello to
/// (`SessionClient.closeDeadline`) passes as soon as the close is sent: a command's close can be logged
/// `session_close_unconfirmed` though its answer comes, and no test here relies on a close being confirmed.
final class SteppingClock: Clock, Sendable {
  struct Instant: InstantProtocol {
    var offset: Duration

    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  let step: Duration
  private let next = Mutex(Duration.zero)

  init(step: Duration) { self.step = step }

  var now: Instant {
    next.withLock { next in
      defer { next += step }
      return Instant(offset: next)
    }
  }

  var minimumResolution: Duration { .zero }

  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    next.withLock { $0 = max($0, deadline.offset) }
  }
}

/// Runs `body` with the address of `application`, listening on a loopback port.
func serving(
  _ application: some ApplicationProtocol, _ body: @Sendable (String) async throws -> Void
) async throws {
  try await application.test(.live) { client in
    try await body(try liveServerAddress(port: try #require(client.port)))
  }
}

/// A copy of the descriptor this process holds the file at `path` open for writing with, sharing its open file
/// description as the copy a child being started has does. The caller closes it.
func copyOfWriterDescriptor(of path: String) throws -> Int32 {
  var named = stat()
  try #require(lstat(path, &named) == 0)
  let held = (0..<getdtablesize()).first { descriptor in
    var opened = stat()
    return fstat(descriptor, &opened) == 0 && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
      && fcntl(descriptor, F_GETFL) & O_ACCMODE == O_WRONLY
  }
  let copy = fcntl(try #require(held, "no writer holds \(path)"), F_DUPFD_CLOEXEC, 0)
  try #require(copy >= 0)
  return copy
}

/// The address of a live test server listening on `port`. The server binds `localhost`, which NIO resolves to the
/// first address `getaddrinfo` gives with no hints, so this resolves it the same way. Trying each loopback address
/// for a listener instead can find another process's, on the other address family with the same port number.
func liveServerAddress(port: Int) throws -> String {
  var found: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo("localhost", "\(port)", nil, &found) == 0, let address = found else {
    throw SceneError.localhostUnresolved
  }
  defer { freeaddrinfo(found) }
  var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
  guard
    getnameinfo(
      address.pointee.ai_addr, address.pointee.ai_addrlen, &numeric, socklen_t(numeric.count), nil, 0,
      NI_NUMERICHOST)
      == 0
  else { throw SceneError.localhostUnresolved }
  let host = String(decoding: numeric.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  return host.contains(":") ? "http://[\(host)]:\(port)" : "http://\(host):\(port)"
}

/// The 64-hex job id on a `job_id:` line.
/// The job id a failure message names, as in "job <id> was submitted".
func jobID(inFailure error: String) throws -> String {
  let range = try #require(error.firstMatch(of: #/job ([0-9a-f]{64}) /#))
  return String(range.output.1)
}

func jobID(in output: String) throws -> String {
  let line = try #require(output.split(separator: "\n").first { $0.hasPrefix("job_id: ") })
  return String(line.dropFirst("job_id: ".count))
}

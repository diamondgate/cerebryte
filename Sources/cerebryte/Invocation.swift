import CerebryteAPI
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime
import Synchronization

/// The command's exit status (docs/cli.md, "Exit codes").
enum ExitStatus: Int32 {
  case done = 0
  /// The coordinator refused, or the client did on its behalf; the reason is on standard error.
  case refused = 1
  case usage = 2
  /// Nothing reached the coordinator, or nothing came back before any request left: nothing was carried out.
  case unreachable = 3
  /// The client's own state or trust: not enrolled, a state directory or key not as it must be, a roster that
  /// does not verify or is past its bound, or a coordinator the roster does not name.
  case local = 4
  /// A request left the client and no answer it could read came back: it may have been carried out.
  case outcomeUnknown = 5
}

/// Why a command did not finish, and what it says on standard error.
enum Failure: Error {
  case usage(String)
  case refused(reason: String, status: Int?)
  case unreachable
  case outcomeUnknown(String)
  /// A read that left the client got no answer it could accept: like ``outcomeUnknown(_:)``, but a read changes
  /// nothing.
  case readUnanswered(String)
  case local(String)
  /// `submit --wait` gave up on job `jobID`, which had not ended by `deadline`, when it could no longer be running.
  case waitEnded(jobID: String, deadline: Int64)
  /// `failure`, with what became of the job it concerned.
  indirect case noted(Failure, String)

  var status: ExitStatus {
    switch self {
    case .usage: .usage
    case .refused: .refused
    case .unreachable: .unreachable
    case .outcomeUnknown, .readUnanswered, .waitEnded: .outcomeUnknown
    case .local: .local
    case .noted(let failure, _): failure.status
    }
  }

  /// The stable reason the failure's message starts with.
  var token: String {
    switch self {
    case .usage: "usage"
    case .refused(let reason, _): reason
    case .unreachable: "coordinator_unreachable"
    case .outcomeUnknown(let reason), .readUnanswered(let reason): reason
    case .local(let message):
      Self.isToken(message.prefix { $0 != ":" }) ? String(message.prefix { $0 != ":" }) : "local_failure"
    case .waitEnded: "wait_ended"
    case .noted(let failure, _): failure.token
    }
  }

  private static func isToken(_ text: Substring) -> Bool {
    !text.isEmpty && text.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
  }

  /// This failure, with `note` on what became of the job it concerned; one that says so already is kept.
  func noting(_ note: String) -> Failure {
    if case .waitEnded = self { return self }
    return .noted(self, note)
  }

  /// - Parameter coordinator: the address the command was given.
  func message(coordinator: String) -> String {
    switch self {
    case .usage(let message): message
    case .refused(let reason, let status?): "refused: \(reason) (HTTP \(status))"
    case .refused(let reason, nil): "refused: \(reason)"
    case .unreachable:
      "coordinator_unreachable: no answer from \(coordinator); nothing was carried out"
    case .outcomeUnknown(let reason):
      "outcome_unknown (\(reason)): no answer came back, so the request may have run; check with "
        + "`cerebryte jobs`"
    case .readUnanswered("invalid_response"):
      "outcome_unknown (invalid_response): the answer was not one the client accepts; a read changes nothing, so "
        + "ask again"
    case .readUnanswered(let reason):
      "outcome_unknown (\(reason)): the answer was lost; a read changes nothing, so ask again"
    case .local(let message): message
    case .waitEnded(let jobID, let deadline):
      "wait_ended: job \(jobID) was submitted, but had not ended by \(Text.time(deadline)), when it could no "
        + "longer be running; see it with `cerebryte status \(jobID)`"
    case .noted(.outcomeUnknown(let reason), let note):
      "outcome_unknown (\(reason)): no answer came back, so the request may have run; \(note)"
    case .noted(let failure, let note): "\(failure.message(coordinator: coordinator)); \(note)"
    }
  }

  init(_ failure: ClientFailure) {
    switch failure {
    case .refused(let problem): self = .refused(reason: problem.reason, status: problem.status)
    case .unreachable: self = .unreachable
    case .outcomeUnknown(let cause): self = .outcomeUnknown(cause.reason)
    case .rosterStale:
      self = .local(
        "client_roster_stale: no current roster checkpoint, even from the coordinator; nothing was sent")
    case .responderNotRouting:
      self = .local("responder_not_routing: the roster names no such coordinator; nothing was sent to it")
    default: self = .local("\(failure.reason): nothing was carried out")
    }
  }
}

/// One invocation's client: its identity, its roster and the one session it holds with the coordinator, opened when
/// first needed, closed when the command ends. Nothing of the session is written anywhere.
struct Invocation: Sendable {
  let stateDirectory: String
  let identity: SessionIdentity
  let roster: ClientRoster
  /// The job specs this client submitted, which its results are judged against.
  let submittedJobs: SubmittedJobs
  /// How many days after it was recorded a spec is kept at least; it is pruned only once its job can no longer run
  /// too (``JobSpecRetention``).
  let jobSpecRetentionDays: Int64
  let session: SessionClient
  let carrier: any SessionCarrier & EnrollmentTransport
  /// The generated API client, carried inside the session.
  let api: Client
  /// The body of the API's last answer, as it came.
  let lastAnswer: LastAnswer
  /// Whether the command prints the API's JSON rather than text.
  let printsJSON: Bool
  let environment: Environment
  let logger: Logger

  /// Runs `body` with the client the state directory holds, then closes its session, whatever `body` did.
  static func run<T>(
    _ options: GlobalOptions, in environment: Environment, logger: Logger,
    _ body: (Invocation) async throws(Failure) -> T
  ) async throws(Failure) -> T {
    let invocation = try open(options, in: environment, logger: logger)
    return try await invocation.closing(after: body).get()
  }

  /// Runs `body` with this client, then closes its session, whatever `body` did.
  func closing<T>(after body: (Invocation) async throws(Failure) -> T) async -> Result<T, Failure> {
    let result: Result<T, Failure>
    do {
      result = .success(try await body(self))
    } catch {
      result = .failure(error)
    }
    await session.close()
    return result
  }

  /// The client the state directory holds, its session not yet opened. Waits for another process's lock on the
  /// directory, so blocks its thread.
  static func open(
    _ options: GlobalOptions, in environment: Environment, logger: Logger
  ) throws(Failure) -> Invocation {
    let directory = try StateDirectory.path(option: options.stateDirectory, in: environment)
    let address = try address(options)
    let retentionDays = try JobSpecRetention.days(option: options.jobSpecRetentionDays, in: environment)
    let database = try openEnrolledDatabase(in: directory, environment)
    let identity = try loadIdentity(directory: directory, database: database)
    let roster = try loadRoster(
      directory: directory, database: database, identity: identity, environment: environment, logger: logger)
    let carrier = environment.connect(address, logger)
    let terminal = environment.terminal
    let warningSeconds = options.clockOffsetWarningSeconds
    let session = SessionClient(
      identity: identity, roster: roster, carrier: carrier, clock: environment.wallClock, logger: logger,
      monotonic: environment.monotonic,
      onSessionOpened: environment.sessionOpened
        ?? { opened in warnOfClockOffset(opened, beyond: warningSeconds, on: terminal) })
    let lastAnswer = LastAnswer()
    let api = Client(
      serverURL: address.url, transport: SessionClientTransport(client: session), middlewares: [lastAnswer])
    return Invocation(
      stateDirectory: directory, identity: identity, roster: roster,
      submittedJobs: SubmittedJobs(database: database), jobSpecRetentionDays: retentionDays, session: session,
      carrier: carrier, api: api, lastAnswer: lastAnswer, printsJSON: options.json, environment: environment,
      logger: logger)
  }

  /// The warning of a clock further off than `seconds` that a session opened showed, on standard error: signed
  /// requests carry their time, and verifiers refuse those too far from their own.
  private static func warnOfClockOffset(
    _ opened: OpenedSession, beyond seconds: Int64, on terminal: any Terminal
  ) {
    guard opened.clockOffsetSeconds.magnitude > seconds.magnitude else { return }
    terminal.write(
      "cerebryte: clock_offset: the coordinator's clock is \(opened.clockOffsetSeconds) s from this one (bound "
        + "\(opened.clockOffsetBoundSeconds) s), more than \(seconds) s; check both clocks\n", to: .error)
  }

  static func address(_ options: GlobalOptions) throws(Failure) -> CoordinatorAddress {
    do {
      return try options.coordinatorAddress
    } catch {
      throw .usage("\(error)")
    }
  }

  /// The client's database in `directory`, which must already be the client's state directory.
  static func openDatabase(in directory: String, _ environment: Environment) throws(Failure) -> Database {
    do {
      try OwnerOnlyPath.checkDirectory(directory)
      return try StateDatabase.open(
        ClientDatabase.kind, in: directory, at: wholeSeconds(environment.wallClock.now()),
        busyTimeoutMilliseconds: environment.stateLockWaitMilliseconds)
    } catch {
      throw unusable(directory, error)
    }
  }

  /// The client's database, which only `enroll` creates: a directory without one holds no enrolled identity and
  /// is left as it was, so a mistyped `--state-directory` gains no database.
  private static func openEnrolledDatabase(in directory: String, _ environment: Environment) throws(Failure)
    -> Database
  {
    do {
      try OwnerOnlyPath.checkDirectory(directory)
    } catch {
      throw unusable(directory, error)
    }
    var info = stat()
    guard lstat("\(directory)/\(ClientDatabase.kind.name).sqlite", &info) == 0 else {
      guard errno == ENOENT else { throw .local("state_directory_unusable: \(directory): errno \(errno)") }
      throw notEnrolled(directory)
    }
    return try openDatabase(in: directory, environment)
  }

  private static func unusable(_ directory: String, _ error: any Error) -> Failure {
    guard case .lockedByAnotherProcess = error as? StorageError else {
      return .local("state_directory_unusable: \(directory): \(error)")
    }
    return .local(
      "state_directory_busy: \(directory): another cerebryte command is using it; run this one again once it ends"
    )
  }

  private static func notEnrolled(_ directory: String) -> Failure {
    .local("not_enrolled: \(directory) holds no enrolled identity; run `cerebryte enroll`")
  }

  /// The pinned identity, with its key. One return per branch: no `let` assigned in a `do` with a pattern `catch`,
  /// which a Swift 6.3 optimizer pass crashes on.
  private static func loadIdentity(directory: String, database: Database) throws(Failure) -> SessionIdentity {
    do {
      return try ClientIdentity.load(stateDirectory: directory, database: database)
    } catch .notEnrolled {
      throw notEnrolled(directory)
    } catch {
      throw .local("identity_unusable: \(error)")
    }
  }

  private static func loadRoster(
    directory: String, database: Database, identity: SessionIdentity, environment: Environment, logger: Logger
  ) throws(Failure) -> ClientRoster {
    do {
      return try ClientRoster(
        stateDirectory: directory, database: database, identity: identity, clock: environment.wallClock,
        logger: logger)
    } catch {
      throw .local("roster_unusable: \(error)")
    }
  }

  /// Calls an operation of the API through the session. A refusal inside the session is answered by the coordinator,
  /// so its reason is the coordinator's; a failure of the session is the client's. Anything else came back after the
  /// request left, unread: its outcome is unknown.
  func call<Output>(_ operation: () async throws -> Output) async throws(Failure) -> Output {
    do {
      return try await operation()
    } catch let error as ClientError {
      if let failure = error.underlyingError as? ClientFailure { throw Failure(failure) }
      throw .outcomeUnknown("invalid_response")
    } catch {
      throw .outcomeUnknown("invalid_response")
    }
  }

  /// `body`, a read of the API: one that got no answer it could accept changed nothing.
  func reading<Output>(_ body: () async throws(Failure) -> Output) async throws(Failure) -> Output {
    do {
      return try await body()
    } catch {
      guard case .outcomeUnknown(let reason) = error else { throw error }
      throw .readUnanswered(reason)
    }
  }

  /// The body of an answer the API defines, decoded; one that does not decode came back after the request left.
  func decoded<Body>(_ body: () throws -> Body) throws(Failure) -> Body {
    do {
      return try body()
    } catch {
      throw .outcomeUnknown("invalid_response")
    }
  }

  /// The refusal an operation answered with.
  static func refusal(_ status: Int, _ problem: Components.Responses.Problem) -> Failure {
    guard let checked = try? CoordinatorProblem(status: status, problem) else {
      return .outcomeUnknown("invalid_response")
    }
    return .refused(reason: checked.reason, status: checked.status)
  }

  /// Signs and sends `request` once, and once more when the coordinator answers that its roster changed under it,
  /// as the API asks: the same bytes are then checked under the roster held.
  func sendingAgainOnRosterChange<Output>(
    _ request: () async throws(Failure) -> Output
  ) async throws(Failure) -> Output {
    do {
      return try await request()
    } catch {
      guard case .refused(let reason, let status) = error, reason == "roster_changed", status == 409 else {
        throw error
      }
      return try await request()
    }
  }

  /// Reads the prekey directory with a signed request, and adopts the rosters and checkpoint it delivers that verify
  /// from the trust file.
  func readDirectory() async throws(Failure) -> Components.Schemas.Directory {
    let requests = JobRequests(identity: identity, clock: environment.wallClock)
    let directory = try await reading { () async throws(Failure) in
      try await sendingAgainOnRosterChange { () async throws(Failure) in
        let request = try signed { () throws(JobRequestError) in
          try requests.directoryRequest(under: roster.held)
        }
        let answer = try await call { try await api.readDirectory(body: .signed(request)) }
        switch answer {
        case .ok(let ok): return try decoded { try ok.body.json }
        case .default(let status, let problem): throw Self.refusal(status, problem)
        }
      }
    }
    let delivered = try decoded {
      DeliveredRosters(
        rosters: directory.rosters.map { Data($0.data) },
        rosterVersion: try DeliveredRosters.version(directory.roster_version),
        checkpoint: directory.roster_checkpoint.map { Data($0.data) })
    }
    do {
      try roster.receive(delivered)
    } catch {
      throw Failure(error)
    }
    return directory
  }

  /// The body of the API's last answer, as it came.
  func lastAnswerBody() throws(Failure) -> Data {
    guard let body = lastAnswer.body else { throw .outcomeUnknown("invalid_response") }
    return body
  }

  /// Writes the API's last answer, unchanged but for characters a terminal would act on.
  func printAnswer() throws(Failure) { try printAnswer(try lastAnswerBody()) }

  /// Writes `body`, an answer of the API, unchanged but for characters a terminal would act on.
  func printAnswer(_ body: Data) throws(Failure) {
    guard let safe = Text.terminalSafe(json: body) else { throw .outcomeUnknown("invalid_response") }
    environment.terminal.write(safe, to: .output)
  }

  /// Writes `lines`, each a line of its own whatever it holds.
  func print(lines: [String]) {
    environment.terminal.write(lines.map { Text.printable($0) + "\n" }.joined(), to: .output)
  }

  func warn(_ text: String) { environment.terminal.write("cerebryte: \(text)\n", to: .error) }

  /// Writes `value` to standard error as one line of JSON, for a machine to read beside the API's JSON.
  func writeLine(json value: some Encodable) throws(Failure) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let encoded = try? encoder.encode(value), let safe = Text.terminalSafe(json: encoded) else {
      throw .local("the line for standard error does not encode as JSON")
    }
    environment.terminal.write(safe, to: .error)
  }
}

/// Keeps the body of the last answer the generated client received, as it came, for `--json`.
final class LastAnswer: ClientMiddleware, Sendable {
  private let held = Mutex<Data?>(nil)

  var body: Data? { held.withLock { $0 } }

  func intercept(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
    next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
  ) async throws -> (HTTPResponse, HTTPBody?) {
    let (response, answer) = try await next(request, body, baseURL)
    guard let answer else {
      held.withLock { $0 = nil }
      return (response, nil)
    }
    let bytes = try await Data(collecting: answer, upTo: Frame.maximumPlaintextCount)
    held.withLock { $0 = bytes }
    return (response, HTTPBody(bytes))
  }
}

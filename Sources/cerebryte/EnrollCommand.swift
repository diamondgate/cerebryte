import ArgumentParser
import CerebryteClient
import CerebryteDeviceEnrollment
import CerebryteEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

struct Enroll: Command {
  static let configuration = CommandConfiguration(
    abstract: "Enroll this Mac as an operator device, printing the words to compare.",
    discussion: """
      Makes the identity key, in this Mac's Secure Enclave unless --software-key, sends the request through the \
      coordinator and prints 12 words: check that the authority shows the same first six, then type the last six \
      there to approve. It waits for the answer, checks it and adopts the fleet's roster, and exits once enrolled \
      or once the enrollment ends. The bundle holds a single-use token: give a file holding it, or - to read it \
      from standard input, never the bundle itself, since a value on the command line is visible in other users' \
      process listings. Run again without --bundle to resume an enrollment that was stopped. The state directory \
      is created, mode 0700, if it is missing, once the bundle parses. Without --coordinator it sends to the \
      address the bundle names, and resumed, to the address it saved with the request, refusing one \
      --coordinator would refuse; resumed with no address saved, to the default. It says on standard error \
      where it sends before it sends anything, and how far the coordinator's clock is from this Mac's, and stops \
      before sending anything when that is certainly more than --clock-offset-limit-seconds.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "A file holding the enrollment bundle (owner-only), or - to read it from standard input.")
  var bundle: String?

  @Option(help: "The id the bundle's token grants.")
  var id: String?

  @Flag(
    help: """
      Hold the identity key in software rather than in this Mac's Secure Enclave. The roster records it, and \
      approval stays below the ceiling.
      """)
  var softwareKey = false

  @Flag(
    help: """
      Report that the words are compared at this Mac's own console. Without it the request reports a remote \
      confirmation, and approval stays below the ceiling.
      """)
  var confirmedAtConsole = false

  @Option(
    help: """
      Stop before sending anything when the coordinator's clock is certainly further than this many seconds from \
      this Mac's, 2 to 120.
      """)
  var clockOffsetLimitSeconds: Int64 = ClientEnrollment.defaultClockOffsetLimitMilliseconds / 1_000

  /// The most a bundle file may hold.
  static let bundleLimit = 64 << 10
  static let clockOffsetLimitRange: ClosedRange<Int64> = 2...120

  func validate() throws {
    guard Self.clockOffsetLimitRange.contains(clockOffsetLimitSeconds) else {
      throw ValidationError("--clock-offset-limit-seconds must be 2 to 120.")
    }
    guard bundle != nil else {
      guard id == nil, !softwareKey, !confirmedAtConsole else {
        throw ValidationError("--id, --software-key and --confirmed-at-console go with --bundle.")
      }
      return
    }
    guard let id, Token.isValid(id) else {
      throw ValidationError("--id must be the roster name the token grants.")
    }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    let directory = try StateDirectory.path(option: global.stateDirectory, in: environment)
    let files = EnrollmentFiles(stateDirectory: directory)
    // Nothing is created until the bundle parses, with an address that is taken, or an enrollment is under way to
    // resume.
    let parsed = try parsedBundle(in: environment)
    let line = parsed?.line
    if line == nil { try await Self.requireUnderWay(in: directory, files: files) }
    let chosen = try coordinator(bundleAddress: parsed?.addressHint)
    do {
      try OwnerOnlyPath.ensureDirectory(directory)
    } catch {
      throw .local("state_directory_unusable: \(directory): \(error)")
    }
    let database = try Invocation.openDatabase(in: directory, environment)
    // Read only once the database holds the state directory's lock, so no other enroll replaces it meanwhile.
    let address: CoordinatorAddress
    let source: CoordinatorSource
    if let chosen {
      (address, source) = chosen
    } else {
      (address, source) = try resumedCoordinator(files: files)
    }
    if let line { try handOff(line, in: directory) }
    try show(address, from: source, in: environment)
    let ending = EnrollmentEnding()
    let clock = EnrollmentClockReading()
    let terminal = TerminalLogHandler(terminal: environment.terminal, logLevel: logger.logLevel)
    let enrolling = Logger(label: "cerebryte") { _ in
      MultiplexLogHandler([terminal, ending.handler, clock.handler])
    }
    var enrollment = ClientEnrollment(
      stateDirectory: directory, database: database, transport: environment.connect(address, enrolling),
      coordinatorAddress: address, replacesKeptAddress: source == .option, wallClock: environment.wallClock,
      monotonic: environment.monotonic, clockOffsetLimitMilliseconds: clockOffsetLimitSeconds * 1_000,
      logger: enrolling)
    var shown = false
    var shownReading: EnrollmentClockReading.Reading?
    while true {
      let progress = try await Self.advance(&enrollment)
      if let reading = clock.latest, reading != shownReading {
        try show(reading, in: environment)
        shownReading = reading
      }
      if progress == .enrolled { break }
      switch await Self.progress(of: files) {
      case .sent(let requestID, let fingerprint) where !shown:
        show(requestID, fingerprint, in: environment)
        shown = true
      case .ended where ending.lastReason == "clock_offset_exceeded":
        throw Failure.refused(reason: "clock_offset_exceeded", status: nil).noting(
          "nothing was sent: set this Mac's clock right, then enroll again with the same bundle")
      case .ended:
        throw .refused(reason: ending.lastReason ?? ProblemReason.unrecognized, status: nil)
      default:
        break
      }
      if progress == .wait {
        do {
          try await environment.sleeper.sleep(for: environment.pollInterval)
        } catch {
          throw .local("enrollment_stopped: run `cerebryte enroll` again to resume it")
        }
      }
    }
    try enrolled(directory: directory, database: database, in: environment, logger: logger)
  }

  /// The bundle's line and the coordinator address it names, once it parses; nil without --bundle.
  private func parsedBundle(in environment: Environment) throws(Failure) -> (
    line: String, addressHint: String
  )? {
    guard let bundle else { return nil }
    let line = try Self.bundleLine(bundle, in: environment)
    do {
      return (line, try EnrollmentBundle(parsing: line).addressHint)
    } catch {
      throw .usage("the bundle is refused: \(error.rawValue)")
    }
  }

  /// Where the enrollment sends, and why there.
  private enum CoordinatorSource: String {
    case option, bundle, saved
    case standard = "default"

    var reason: String {
      switch self {
      case .option: "as --coordinator gives"
      case .bundle: "the address the bundle names"
      case .saved: "the address saved with the request"
      case .standard: "the default"
      }
    }
  }

  /// --coordinator, else the address the bundle given names; nil for an enrollment resumed without
  /// --coordinator. The bundle's address is checked as --coordinator is: it carries no authority, but a name
  /// could resolve anywhere.
  private func coordinator(bundleAddress hint: String?) throws(Failure) -> (
    CoordinatorAddress, CoordinatorSource
  )? {
    guard global.givenCoordinator == nil else { return (try Invocation.address(global), .option) }
    return try hint.map { hint throws(Failure) in try Self.bundleAddress(hint) }
  }

  /// For an enrollment resumed without --coordinator: the address saved with the request, else, before the
  /// request is saved, the address the bundle handed over names, else the default. Each is checked as
  /// --coordinator is, since a file can be changed.
  private func resumedCoordinator(files: EnrollmentFiles) throws(Failure) -> (
    CoordinatorAddress, CoordinatorSource
  ) {
    if let saved = try Self.savedAddress(in: files) {
      do {
        return (try CoordinatorAddress(saved), .saved)
      } catch {
        throw .usage(
          "the coordinator address saved with the request, \(saved), is refused: \(error); nothing was sent: "
            + "give the coordinator's address with --coordinator")
      }
    }
    if let hint = try Self.handedOffAddress(in: files) { return try Self.bundleAddress(hint) }
    return (try Invocation.address(global), .standard)
  }

  /// The bundle's address, as `http` when it has no scheme.
  private static func bundleAddress(_ hint: String) throws(Failure) -> (
    CoordinatorAddress, CoordinatorSource
  ) {
    do {
      return (try CoordinatorAddress(hint.contains("://") ? hint : "http://" + hint), .bundle)
    } catch {
      throw .usage(
        "the bundle's coordinator address, \(hint), is refused: \(error); nothing was sent: give the "
          + "coordinator's address with --coordinator")
    }
  }

  /// The address the bundle handed over names, while its request is not yet saved; nil when none is handed over,
  /// or the handoff is not one `enroll` wrote, which ends the enrollment before anything is sent.
  private static func handedOffAddress(in files: EnrollmentFiles) throws(Failure) -> String? {
    do {
      return try files.handedOffAddressHint()
    } catch {
      guard case .malformed = error else { throw .local("state_directory_unusable: \(error)") }
      return nil
    }
  }

  /// The coordinator address saved with the request, unchecked; nil when none was saved for it, as for an
  /// enrollment saved before addresses were.
  private static func savedAddress(in files: EnrollmentFiles) throws(Failure) -> String? {
    do {
      return try files.coordinatorAddress()
    } catch {
      guard case .malformed = error else { throw .local("state_directory_unusable: \(error)") }
      throw .usage(
        "the coordinator address saved with the request is refused: \(error); nothing was sent: give the "
          + "coordinator's address with --coordinator")
    }
  }

  /// Refuses a run without --bundle unless `directory` holds an enrollment under way, creating nothing.
  private static func requireUnderWay(in directory: String, files: EnrollmentFiles) async throws(Failure) {
    let none = Failure.usage("no enrollment is under way in \(directory): give --bundle")
    do {
      try OwnerOnlyPath.checkDirectory(directory)
    } catch .io(_, let code) where code == ENOENT {
      throw none
    } catch {
      throw .local("state_directory_unusable: \(directory): \(error)")
    }
    guard case .ended = await progress(of: files) else { return }
    guard (try? FleetTrustFile.load(from: directory)) == nil else {
      throw .local("already_enrolled: \(directory) is enrolled")
    }
    throw none
  }

  private func handOff(_ line: String, in directory: String) throws(Failure) {
    do {
      try ClientEnrollment.handOff(
        bundle: line, id: id ?? "", keyStorage: softwareKey ? .software : .hardware,
        confirmedAtConsole: confirmedAtConsole, in: directory)
    } catch .enrolled {
      throw .local("already_enrolled: \(directory) is enrolled")
    } catch .underWay {
      throw .local(
        "enrollment_under_way: run `cerebryte enroll` without --bundle to resume the enrollment in \(directory)"
      )
    } catch {
      throw .local("state_directory_unusable: \(error)")
    }
  }

  /// The bundle's line: from standard input for `-`, otherwise the first line of an owner-only file.
  private static func bundleLine(_ source: String, in environment: Environment) throws(Failure) -> String {
    guard source != "-" else { return (environment.terminal.readLine() ?? "").trimmed }
    guard let contents = try bundleFile(source) else {
      throw .usage("the bundle file \(source) is larger than a bundle")
    }
    return String(String(decoding: contents, as: UTF8.self).prefix { $0 != "\n" }).trimmed
  }

  private static func bundleFile(_ path: String) throws(Failure) -> Data? {
    do {
      return try OwnerOnlyPath.contents(of: path, limit: bundleLimit)
    } catch {
      throw .usage("the bundle file \(path) is not an owner-only file this user can read: \(error)")
    }
  }

  private static func advance(_ enrollment: inout ClientEnrollment) async throws(Failure)
    -> EnrollmentProgress
  {
    do {
      return try await enrollment.advance()
    } catch .enrollment(.storage(let error)) where error.isUntrustedPath {
      throw .local("state_directory_unusable: \(error)")
    } catch {
      throw .local("enrollment_stopped (\(error)): run `cerebryte enroll` again to resume it")
    }
  }

  /// How far the enrollment in `files` got, from the files alone, without waiting.
  private static func progress(of files: EnrollmentFiles) async -> HandoffOutcome {
    await files.awaitRequest(within: .zero, polling: .zero, clock: ContinuousClock())
  }

  /// Where the enrollment sends, on standard error: one line of JSON with --json.
  private func show(
    _ address: CoordinatorAddress, from source: CoordinatorSource, in environment: Environment
  ) throws(Failure) {
    let url = address.url.absoluteString
    guard !global.json else {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let fields = ["coordinator": url, "coordinator_source": source.rawValue]
      guard let encoded = try? encoder.encode(fields) else {
        throw .local("the coordinator's address does not encode as JSON")
      }
      environment.terminal.write(String(decoding: encoded, as: UTF8.self) + "\n", to: .error)
      return
    }
    environment.terminal.write("cerebryte: coordinator: sending to \(url), \(source.reason)\n", to: .error)
  }

  /// The clock offset the enrollment measured, on standard error: one line of JSON with --json.
  private func show(_ reading: EnrollmentClockReading.Reading, in environment: Environment) throws(Failure) {
    guard !global.json else {
      let fields = [
        "clock_offset_bound_milliseconds": reading.boundMilliseconds,
        "clock_offset_limit_milliseconds": reading.limitMilliseconds,
        "clock_offset_milliseconds": reading.offsetMilliseconds,
      ]
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      guard let encoded = try? encoder.encode(fields) else {
        throw .local("the clock offset does not encode as JSON")
      }
      environment.terminal.write(String(decoding: encoded, as: UTF8.self) + "\n", to: .error)
      return
    }
    environment.terminal.write(
      "cerebryte: clock_offset: the coordinator's clock is \(reading.offsetMilliseconds) ms from this one (bound "
        + "\(reading.boundMilliseconds) ms, limit \(reading.limitMilliseconds) ms)\n", to: .error)
  }

  private func show(_ requestID: UUID, _ fingerprint: EnrollmentFingerprint, in environment: Environment) {
    let id = requestID.uuidString.lowercased()
    guard !global.json else {
      let words = fingerprint.groups.map { $0.map { "\"\($0)\"" }.joined(separator: ",") }
      let groups = words.map { "[\($0)]" }.joined(separator: ",")
      environment.terminal.write("{\"request_id\":\"\(id)\",\"words\":[\(groups)]}\n", to: .output)
      return
    }
    let words = fingerprint.groups.map { $0.joined(separator: " ") }.joined(separator: "   ")
    environment.terminal.write(
      """
      Request \(id) is waiting for approval. Compare these words with the authority's:

        \(words)

      If the first six match, type the last six at the authority to approve.

      """, to: .output)
  }

  private func enrolled(
    directory: String, database: Database, in environment: Environment, logger: Logger
  ) throws(Failure) {
    let (id, version, relay) = try Self.adopted(
      directory: directory, database: database, in: environment, logger: logger)
    let uses = relay.map(\.rawValue)
    let text =
      global.json
      ? "{\"identity_id\":\"\(id)\",\"relay\":[\(uses.map { "\"\($0)\"" }.joined(separator: ","))],"
        + "\"roster_version\":\(version)}"
      : "Enrolled as \(id), an operator device, at roster version \(version), with relay marks: "
        + "\(uses.isEmpty ? "none" : uses.joined(separator: ", "))."
    environment.terminal.write(text + "\n", to: .output)
  }
}

extension Enroll {
  /// The id the enrollment pinned, the version of the roster it adopted, and the relay marks that roster gives the
  /// id, as the client loads them: the bundle carries no mark, so the roster is where the device learns them.
  fileprivate static func adopted(
    directory: String, database: Database, in environment: Environment, logger: Logger
  ) throws(Failure) -> (id: String, version: UInt64, relay: [RelayUse]) {
    do {
      let identity = try ClientIdentity.load(stateDirectory: directory, database: database)
      let roster = try ClientRoster(
        stateDirectory: directory, database: database, identity: identity, clock: environment.wallClock,
        logger: logger)
      let head = roster.held.head
      return (
        identity.id, head.rosterVersion, head.document.identities.first { $0.id == identity.id }?.relay ?? []
      )
    } catch {
      throw .local("enrolled, but the client cannot start: \(error)")
    }
  }
}

extension String {
  fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension StorageError {
  /// A file the state directory holds that is not this user's owner-only file: running again finds it the same.
  fileprivate var isUntrustedPath: Bool {
    switch self {
    case .symbolicLinkInPath, .wrongOwner, .insecurePermissions, .notARegularFile: true
    default: false
    }
  }
}

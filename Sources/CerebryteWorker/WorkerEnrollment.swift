import CerebryteEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// How far one step of an enrollment got.
enum EnrollmentProgress: Equatable {
  /// It made a step; take the next one now.
  case advanced
  /// It has to wait: for a bundle, the response, or the coordinator.
  case wait
  /// The worker is enrolled: its trust file, its pinned id and its chain are in place.
  case enrolled
}

/// Why an enrollment step stopped.
enum EnrollmentStop: Error {
  /// A definitive refusal: the enrollment ends, what it made is removed, and the worker waits for another bundle.
  /// `responseRefused` when the authority's answer failed its checks, which raises an alert.
  case refused(reason: String, responseRefused: Bool = false)
  /// A local failure: the worker stops, and resumes where it was at its next start.
  case local(WorkerStartupError)
}

/// A worker enrolling from a bundle handed over by `cerebryte-worker enroll` (docs/spec/worker.md, "Enrollment"). It
/// waits for the bundle, checks the authority against it, creates the node key itself (in the Secure Enclave unless
/// told otherwise), sends the request, waits for the answer, catches up the roster chain and checks it, and only then
/// writes the trust file, pins its id and stores the chain. Each step leaves files that say how far it got, so a
/// restart resumes it; a refusal removes them, and nothing of the enrollment stays.
struct WorkerEnrollment {
  /// How often the worker looks for a bundle, a response or a reachable coordinator.
  static let pollInterval = Duration.seconds(2)
  /// The longest a token issued before its bundle arrived can still be open, on clocks within the tolerance: past it
  /// a request still unmade, or unanswered, never will be.
  static let tokenWindow = EnrollmentToken.lifetime + 2 * SignedObjectVerifier.clockTolerance

  let stateDirectory: String
  let database: Database
  let transport: any EnrollmentTransport
  let wallClock: any WallClock
  let alerts: @Sendable (WorkerAlert) -> Void
  let logger: Logger
  private let files: EnrollmentFiles

  /// Whether `awaiting_enrollment` was logged since the last enrollment ended.
  private var awaitingLogged = false
  /// Whether this process logged `enrollment_started` for the bundle it holds.
  private var startLogged = false
  /// Rosters caught up are refused past this many bytes, which the adoption file holds base64-encoded.
  private let catchUpLimit: Int
  /// A response that opened, with the rosters caught up so far; kept in memory only, so a restart fetches it again.
  private var catchUp: (response: OpenedEnrollmentResponse, rosters: [Data])?

  init(
    stateDirectory: String, database: Database, transport: any EnrollmentTransport, wallClock: any WallClock,
    alerts: @escaping @Sendable (WorkerAlert) -> Void, logger: Logger,
    adoptionLimit: Int = EnrollmentFiles.adoptionLimit
  ) {
    self.stateDirectory = stateDirectory
    self.database = database
    self.transport = transport
    self.wallClock = wallClock
    self.alerts = alerts
    self.logger = logger
    files = EnrollmentFiles(stateDirectory: stateDirectory, adoptionLimit: adoptionLimit)
    catchUpLimit = adoptionLimit / 4 * 3
  }

  /// Whether the worker in `stateDirectory` enrolls before it runs: an adoption is still being written, or neither a
  /// node id is pinned nor a trust file is there. A directory holding only one of the two never enrolls.
  static func isNeeded(stateDirectory: String, database: Database) throws(WorkerStartupError) -> Bool {
    let files = EnrollmentFiles(stateDirectory: stateDirectory)
    let adopting: Bool
    let pinned: Bool
    let trusted: Bool
    do {
      adopting = try files.exists(EnrollmentFiles.adoptedName)
      trusted = try files.exists(FleetTrustFile.name)
    } catch {
      throw .enrollment(error)
    }
    do {
      pinned = try NodeIdentity.pinnedNode(in: database) != nil
    } catch {
      throw .identity(error)
    }
    return adopting || (!pinned && !trusted)
  }

  /// Takes steps until the worker is enrolled, sleeping on `clock` whenever it has to wait.
  mutating func run(clock: any Clock<Duration>) async throws(WorkerStartupError) {
    while true {
      switch try await advance() {
      case .enrolled: return
      case .advanced: continue
      case .wait:
        do {
          try await clock.sleep(for: Self.pollInterval)
        } catch {
          throw .stopped
        }
      }
    }
  }

  /// Takes the next step from what the state directory holds.
  mutating func advance() async throws(WorkerStartupError) -> EnrollmentProgress {
    do throws(EnrollmentStop) {
      if let adopted = try adoptedEnrollment() { return try finish(adopted) }
      if let request = try fileStep(files.request()) { return try await pursue(request) }
      if let handoff = try fileStep(files.handoff()) { return try await prepare(handoff) }
    } catch {
      switch error {
      case .refused(let reason, let responseRefused):
        try end(reason: reason, responseRefused: responseRefused)
        return .advanced
      case .local(let error):
        throw error
      }
    }
    if !awaitingLogged {
      logger.info("awaiting_enrollment", metadata: ["state_dir": "\(stateDirectory)"])
      awaitingLogged = true
    }
    return .wait
  }

  // MARK: Preparing the request

  /// Checks the authority the coordinator serves against the bundle, creates the keys and keeps the request, then
  /// lets go of the bundle, which holds the token.
  private mutating func prepare(_ handoff: EnrollmentHandoff) async throws(EnrollmentStop)
    -> EnrollmentProgress
  {
    let now = wholeSeconds(wallClock.now())
    let takenUpAt = try takenUp(at: now)
    if !startLogged {
      startLogged = true
      logger.info(
        "enrollment_started",
        metadata: [
          "node_id": "\(handoff.nodeID)", "key_storage": "\(handoff.keyStorage.rawValue)",
          "confirmation": "\(handoff.confirmedAtConsole ? "at_console" : "remote")",
        ])
    }
    let bundle: EnrollmentBundle
    do {
      bundle = try EnrollmentBundle(parsing: handoff.bundle)
    } catch {
      throw .refused(reason: error.rawValue)
    }
    let authority: VerifiedAuthority
    switch await transport.send(.authority) {
    case .authority(let key, let prekey):
      do {
        authority = try AuthorityPrekey.check(prekey, authorityKey: key, bundle: bundle, clock: wallClock)
      } catch {
        throw .refused(reason: error.reason)
      }
    case .refused(let problem) where problem.isRetryable || problem.reason == "not_found":
      // The authority has not published its prekey yet, or the coordinator is failing: wait for it.
      return try waitWithin(Self.tokenWindow, of: takenUpAt)
    case .unreachable:
      return try waitWithin(Self.tokenWindow, of: takenUpAt)
    case .refused(let problem):
      throw .refused(reason: problem.reason)
    default:
      throw .refused(reason: "invalid_answer")
    }
    let key = try nodeKey(handoff.keyStorage)
    let replyKey = try fileStep(files.replyKey())
    let pending: PendingEnrollment
    do {
      pending = try PendingEnrollment(
        bundle: bundle, authority: authority, kind: .node, id: handoff.nodeID,
        identityKey: EnrollmentKey(
          signer: key,
          protection: KeyProtection(mldsa: handoff.keyStorage, ecdsa: handoff.keyStorage)),
        replyKey: replyKey, confirmation: handoff.confirmedAtConsole ? .localConsole : .remote)
    } catch {
      throw .refused(reason: error.rawValue)
    }
    let saved: Data
    do {
      saved = try pending.saved()
    } catch {
      throw .refused(reason: "signing_failed")
    }
    try fileStep(files.storeRequest(saved))
    try fileStep(files.remove(EnrollmentFiles.handoffName))
    return .advanced
  }

  /// The node key held as `storage` asks, made by this process. A key left by a step a restart cut short is used
  /// again. A Secure Enclave that stopped the process while making a key is not asked again.
  private func nodeKey(_ storage: KeyStorage) throws(EnrollmentStop) -> any CompositeSigningKey {
    switch storage {
    case .software:
      // Once enrolled the worker takes a Secure Enclave key file as its key, whatever else is there.
      guard try !fileStep(files.exists(HardwareNodeKey.name)) else {
        throw .refused(reason: "key_storage_conflict")
      }
      do {
        do {
          return try NodeKeyFile.create(at: NodeKeyFile.path(in: stateDirectory))
        } catch .alreadyExists {
          return try NodeKeyFile.load(at: NodeKeyFile.path(in: stateDirectory))
        }
      } catch {
        throw .local(.identity(.keyFile(error)))
      }
    case .hardware:
      let path = HardwareNodeKey.path(in: stateDirectory)
      guard try fileStep(files.exists(HardwareNodeKey.name)) else {
        guard HardwareNodeKey.isAvailable, try !fileStep(files.hardwareKeyAttempted()) else {
          throw .refused(reason: "hardware_key_unavailable")
        }
        try fileStep(files.markHardwareKeyAttempt())
        do {
          return try HardwareNodeKey.loadOrCreate(at: path)
        } catch .hardwareKeyStorage(let error) {
          // The Secure Enclave made the key and did not stop the process: a restart may ask it again.
          try fileStep(files.remove(EnrollmentFiles.hardwareAttemptName))
          throw .local(.identity(.hardwareKeyStorage(error)))
        } catch {
          throw .refused(reason: "hardware_key_unavailable")
        }
      }
      do {
        return try HardwareNodeKey.load(at: path)
      } catch {
        throw .local(.identity(error))
      }
    }
  }

  // MARK: Sending and waiting

  /// Sends the request until the coordinator holds it, then waits for the response, opens it and catches up.
  private mutating func pursue(_ saved: Data) async throws(EnrollmentStop) -> EnrollmentProgress {
    let pending: PendingEnrollment
    do {
      pending = try PendingEnrollment(restoring: saved)
    } catch {
      throw .refused(reason: "enrollment_state_malformed")
    }
    // A restart after the request was kept, before the bundle was let go.
    try fileStep(files.remove(EnrollmentFiles.handoffName))
    let now = wholeSeconds(wallClock.now())
    guard let sentAt = try fileStep(files.sentAt()) else {
      let takenUpAt = try takenUp(at: now)
      switch await transport.send(.request(pending.envelope.encoded)) {
      case .received:
        try fileStep(files.markSent(at: now))
        logger.info(
          "enrollment_fingerprint_ready", metadata: ["request_id": "\(pending.requestID.lowercased)"])
        return .advanced
      case .refused(let problem) where problem.isRetryable:
        return try waitWithin(Self.tokenWindow, of: takenUpAt)
      case .unreachable:
        return try waitWithin(Self.tokenWindow, of: takenUpAt)
      case .refused(let problem):
        throw .refused(reason: problem.reason)
      default:
        throw .refused(reason: "invalid_answer")
      }
    }
    if catchUp != nil { return try await catchUpChain(pending: pending) }
    switch await transport.send(.response(pending.requestID)) {
    case .response(let response):
      let replyKey = try fileStep(files.replyKey())
      do {
        catchUp = (try pending.open(response, replyKey: replyKey, clock: wallClock), [])
      } catch {
        throw .refused(reason: error.reason, responseRefused: true)
      }
      return try await catchUpChain(pending: pending)
    case .waiting:
      return try waitWithin(Self.tokenWindow, of: sentAt)
    case .refused(let problem) where problem.reason == "not_found":
      // Denied, refused or expired: the coordinator holds the request no longer.
      throw .refused(reason: "request_not_held")
    case .refused(let problem) where problem.isRetryable:
      return .wait
    case .unreachable:
      return .wait
    case .refused(let problem):
      throw .refused(reason: problem.reason)
    default:
      throw .refused(reason: "invalid_answer")
    }
  }

  /// Asks the directory for the rosters after the newest received, signed by the new key, until the chain reaches
  /// the roster the response names; then checks the chain and keeps what is adopted. A coordinator that answers
  /// with nothing new leaves the chain short, which the checks refuse. An outage waits with what was received so far.
  private mutating func catchUpChain(pending: PendingEnrollment) async throws(EnrollmentStop)
    -> EnrollmentProgress
  {
    while let held = catchUp {
      // Read unverified, only to choose what to ask for next: the chain is verified whole before anything is kept.
      let documents = held.rosters.compactMap(Self.document)
      let newest = documents.last?.version ?? 0
      if newest < held.response.rosterVersion {
        let identity = NodeIdentity(nodeID: pending.claim.id, signingKey: try enrollingKey())
        let request: SignedRequest
        do {
          request = try RequestSigner(identity: identity, fleetID: pending.claim.fleetID, clock: wallClock)
            .sign(
              .directoryRequest, body: DirectoryRequestBody(), rosterVersion: newest,
              epoch: documents.map(\.epoch).max() ?? 0)
        } catch {
          throw .refused(reason: "signing_failed")
        }
        let delivered: DeliveredRosters?
        switch await transport.send(.directory(request.encoded)) {
        case .rosters(let rosters): delivered = rosters
        case .refused(let problem) where problem.isRetryable: return .wait
        case .unreachable: return .wait
        case .refused(let problem): delivered = problem.rosters
        default: delivered = nil
        }
        let newer = (delivered?.rosters ?? []).filter { (Self.document($0)?.version ?? 0) > newest }
        if !newer.isEmpty {
          let rosters = held.rosters + newer
          guard rosters.reduce(0, { $0 + $1.count }) <= catchUpLimit else {
            throw .refused(reason: "adoption_too_large")
          }
          catchUp = (held.response, rosters)
          continue
        }
      }
      return try keepAdoption(held, pending: pending)
    }
    return .advanced
  }

  /// Checks the chain caught up and keeps what is adopted, before anything else is written.
  private mutating func keepAdoption(
    _ held: (response: OpenedEnrollmentResponse, rosters: [Data]), pending: PendingEnrollment
  ) throws(EnrollmentStop) -> EnrollmentProgress {
    let adoption: EnrollmentAdoption
    do {
      adoption = try held.response.adopt(chain: held.rosters, clock: wallClock)
    } catch {
      throw .refused(reason: error.reason, responseRefused: true)
    }
    let trust: Data
    do {
      trust = try FleetTrustFile.encode(adoption.trust)
    } catch {
      throw .local(.enrollment(.malformed(path: FleetTrustFile.path(in: stateDirectory))))
    }
    try fileStep(
      files.storeAdopted(
        AdoptedEnrollment(
          trust: trust, nodeID: adoption.id, requestID: pending.requestID,
          rosters: adoption.rosters.map(\.encoded))))
    catchUp = nil
    return .advanced
  }

  /// The roster document `encoded` carries, unverified.
  private static func document(_ encoded: Data) -> RosterDocument? {
    guard let object = try? SignedObject(parsing: encoded) else { return nil }
    return try? StrictJSONBody.decode(RosterDocument.self, from: object.body)
  }

  /// The key the request was made with: the Secure Enclave's when its file is there.
  private func enrollingKey() throws(EnrollmentStop) -> any CompositeSigningKey {
    do {
      return try NodeIdentity.loadKey(in: stateDirectory)
    } catch {
      throw .local(.identity(error))
    }
  }

  // MARK: Adopting

  /// What was adopted, if kept. Once an id is pinned the enrollment cannot end, so a damaged file stops the worker.
  private func adoptedEnrollment() throws(EnrollmentStop) -> AdoptedEnrollment? {
    do {
      return try files.adopted()
    } catch {
      if case .malformed = error, try !isPinned() { throw .refused(reason: "enrollment_state_malformed") }
      throw .local(.enrollment(error))
    }
  }

  private func isPinned() throws(EnrollmentStop) -> Bool {
    do {
      return try NodeIdentity.pinnedNode(in: database) != nil
    } catch {
      throw .local(.identity(error))
    }
  }

  /// Writes what the checks passed, in order: the chain with the pinned id in one transaction, then the trust file,
  /// then removes the enrollment's files. Each write is skipped when a restart finds it done.
  private func finish(_ adopted: AdoptedEnrollment) throws(EnrollmentStop) -> EnrollmentProgress {
    let trust: FleetTrust
    do {
      trust = try FleetTrustFile.decode(adopted.trust)
    } catch {
      throw .local(.enrollment(.malformed(path: files.path(EnrollmentFiles.adoptedName))))
    }
    if try !isPinned() {
      try store(adopted, under: trust)
      return .advanced
    }
    let held: FleetTrust
    do {
      held = try FleetTrustFile.load(from: stateDirectory)
    } catch .missing(path: _) {
      do {
        try FleetTrustFile.create(trust, in: stateDirectory)
      } catch {
        throw .local(.trust(error))
      }
      return .advanced
    } catch {
      throw .local(.trust(error))
    }
    guard (try? FleetTrustFile.encode(held)) == adopted.trust else {
      throw .local(
        .trust(
          .malformed(
            path: FleetTrustFile.path(in: stateDirectory),
            reason: "it is not the trust this enrollment adopted")))
    }
    try fileStep(files.removeAll(nodeKeys: false))
    return .enrolled
  }

  /// Stores the chain, re-checked as the node checks every roster, and pins the id with the node key, in one
  /// transaction: the point after which the worker is enrolled.
  private func store(_ adopted: AdoptedEnrollment, under trust: FleetTrust) throws(EnrollmentStop) {
    let key = try enrollingKey()
    let store = RosterStore(database: database, trust: trust, clock: wallClock)
    let now = wholeSeconds(wallClock.now())
    // Each roster is checked against the one before it, verified in memory, before the transaction: the check reads
    // the replay records through the database, which the transaction holds.
    let verifier = trust.rosterVerifier(clock: wallClock, replayStore: InMemoryReplayStore())
    var checked: [CheckedRoster] = []
    var head: VerifiedRoster?
    do {
      for encoded in adopted.rosters {
        checked.append(try store.check(encoded, after: head))
        head = try verifier.verify(encoded, current: head, highestEpochSeen: head?.document.epoch ?? 0)
      }
    } catch {
      throw .local(.adoption("\(error)"))
    }
    guard
      head?.entry(for: .rosterKey(adopted.nodeID))?.identityKey?.rawRepresentation
        == key.publicKey.rawRepresentation
    else { throw .local(.adoption("the node key is not the key the roster lists for \(adopted.nodeID)")) }
    let rosters: [VerifiedRoster]
    do {
      rosters = try database.withConnection { connection in
        try connection.transaction {
          let stored = try checked.map { try store.adopt($0, in: connection, at: now) }
          try NodeIdentity.pin(adopted.nodeID, publicKey: key.publicKey, in: connection, at: now)
          try connection.appendEvent(at: now, .enrollmentCompleted, reason: adopted.requestID.lowercased)
          return stored
        }
      }
    } catch {
      throw .local(.adoption("\(error)"))
    }
    for roster in rosters {
      logger.info(
        "roster_adopted",
        metadata: [
          "version": "\(roster.rosterVersion)", "epoch": "\(roster.document.epoch)",
          "content_hash": "\(roster.contentHash.lowercaseHex)", "source": "enrollment",
          "development": "\(roster.acceptedUnderDevelopmentKey)",
        ])
    }
    logger.info(
      "enrollment_completed",
      metadata: [
        "node_id": "\(adopted.nodeID)", "request_id": "\(adopted.requestID.lowercased)",
        "roster_version": "\(rosters.last?.rosterVersion ?? 0)",
      ])
  }

  // MARK: Ending

  /// Ends a refused enrollment: removes everything it made, node key included, since it never pinned it.
  private mutating func end(reason: String, responseRefused: Bool) throws(WorkerStartupError) {
    let requestID = (try? files.request()).flatMap { try? PendingEnrollment(restoring: $0) }?.requestID
    if responseRefused, let requestID {
      alerts(.enrollmentResponseRefused(requestID: requestID, reason: reason))
    }
    do {
      // A pinned id keeps its key whatever happens to the files around it.
      let pinned = try NodeIdentity.pinnedNode(in: database) != nil
      try files.removeAll(nodeKeys: !pinned)
    } catch let error as EnrollmentFileError {
      throw .enrollment(error)
    } catch let error as NodeIdentityError {
      throw .identity(error)
    } catch {
      throw .enrollment(.storage(.io(path: stateDirectory, errno: EIO)))
    }
    logger.error(
      "enrollment_failed",
      metadata: ["reason": "\(reason)", "request_id": "\(requestID?.lowercased ?? "none")"])
    awaitingLogged = false
    startLogged = false
    catchUp = nil
  }

  /// Waits, unless `window` seconds have passed since `start`: then the token is closed, and the enrollment ends.
  private func waitWithin(_ window: Int64, of start: Int64) throws(EnrollmentStop) -> EnrollmentProgress {
    guard wholeSeconds(wallClock.now()) <= start + window else {
      throw .refused(reason: "enrollment_expired")
    }
    return .wait
  }

  /// When the bundle was first taken up: `now`, kept, the first time.
  private func takenUp(at now: Int64) throws(EnrollmentStop) -> Int64 {
    if let takenUpAt = try fileStep(files.takenUpAt()) { return takenUpAt }
    try fileStep(files.markTakenUp(at: now))
    return now
  }

  private func fileStep<T>(_ body: @autoclosure () throws(EnrollmentFileError) -> T) throws(EnrollmentStop)
    -> T
  {
    do {
      return try body()
    } catch .malformed {
      throw .refused(reason: "enrollment_state_malformed")
    } catch .tooLarge {
      throw .refused(reason: "adoption_too_large")
    } catch {
      throw .local(.enrollment(error))
    }
  }
}

import CerebryteCore
import CerebryteEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// How far one step of an enrollment got.
package enum EnrollmentProgress: Equatable {
  /// It made a step; take the next one now.
  case advanced
  /// It has to wait: for a bundle, the response, or the coordinator.
  case wait
  /// The device is enrolled: its trust file and its pinned id are in place.
  case enrolled
}

/// Why an enrollment stopped at a local failure: the device stops, and resumes where it was at its next start.
public enum DeviceEnrollmentError: Error, Equatable, Sendable {
  case trust(FleetTrustFileError)
  case identity(NodeIdentityError)
  /// An enrollment file could not be used.
  case enrollment(EnrollmentFileError)
  /// The chain an enrollment adopted could not be stored; the next start tries again.
  case adoption(String)
  /// Stopped before the device was enrolled; the next start resumes the enrollment.
  case stopped
}

/// Where a device pins the id it enrolled under, with its key, once every check passed: the point after which it is
/// enrolled and the enrollment can no longer end.
package protocol EnrollmentPin: Sendable {
  /// Whether an id is pinned.
  func isPinned() async throws(DeviceEnrollmentError) -> Bool
  /// The fleet trust the device holds already, the only trust it enrolls into; nil while it holds none, and the
  /// enrollment writes the trust it adopts.
  func heldTrust() throws(DeviceEnrollmentError) -> FleetTrust?
  /// Pins the adopted id with `key`, together with whatever else the device keeps of the adoption. Called only
  /// while no id is pinned. A refusal ends the enrollment, as any other does: the identity adopted is not one this
  /// device may be.
  func pin(_ adopted: AdoptedEnrollment, key: any CompositeSigningKey, under trust: FleetTrust)
    async throws(EnrollmentStop)
}

/// Why an enrollment step stopped.
package enum EnrollmentStop: Error {
  /// A definitive refusal: the enrollment ends, what it made is removed, and the device waits for another bundle.
  /// `responseRefused` when the authority's answer failed its checks, which raises an alert. `keepsNodeKey` when a
  /// node key is there that the enrollment did not make, which it never removes. `detail` is logged beside the
  /// reason.
  case refused(
    reason: String, responseRefused: Bool = false, keepsNodeKey: Bool = false, detail: String? = nil)
  /// A local failure: the device stops, and resumes where it was at its next start.
  case local(DeviceEnrollmentError)
}

/// A node enrolling from a bundle handed over to its service (docs/spec/worker.md, "Enrollment"), or an operator
/// device enrolling as a client, which holds its identity key in a node key file too. It waits for the bundle, checks
/// the authority against it, creates the node key itself (in the Secure Enclave unless told otherwise), sends the
/// request, waits for the answer, catches up the roster chain and checks it, and only then pins its id and writes the
/// trust file. Each step leaves files that say how far it got, so a restart resumes it; a refusal removes them, and
/// nothing of the enrollment stays.
package struct DeviceEnrollment {
  /// How often the device looks for a bundle, a response or a reachable coordinator.
  package static let pollInterval = Duration.seconds(2)
  /// How long each directory request stays valid, as for every request answered at once.
  static let directoryRequestLifetime: Int64 = 120
  /// The longest a token issued before its bundle arrived can still be open, on clocks within the tolerance: past it
  /// a request still unmade, or unanswered, never will be.
  package static let tokenWindow = EnrollmentToken.lifetime + 2 * SignedObjectVerifier.clockTolerance

  let stateDirectory: String
  /// The kind of identity the request claims: a node, or an operator device enrolling as a client.
  let kind: IdentityKind
  let pin: any EnrollmentPin
  let transport: any EnrollmentTransport
  /// The address `transport` reaches, kept just before the request when given: an operator device's, so
  /// `enroll` resumed sends there again. A node's service is given its coordinator each time it starts.
  let coordinatorAddress: CoordinatorAddress?
  /// Whether `coordinatorAddress` replaces the address kept with the request once the coordinator there holds or
  /// answers it: when the operator gave it for a resumed enrollment.
  let replacesKeptAddress: Bool
  let wallClock: any VerifyingClock
  /// What the device's requests are signed at: its clock as it reads, which on a node may be behind `wallClock`, the
  /// guarded time it judges by (docs/spec/time.md, "Two clocks").
  let signingClock: any SigningClock
  /// How far the device's clock may be from the coordinator's, measured as it reads the authority.
  let clockCheck: EnrollmentClockCheck
  /// Raises `enrollment_response_refused` for the request with this id, refused for this reason.
  let alertResponseRefused: @Sendable (UUID, String) -> Void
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
  /// Whether this process replaced the address kept with the request.
  private var keptAddressReplaced = false

  package init(
    stateDirectory: String, kind: IdentityKind = .node, pin: any EnrollmentPin,
    transport: any EnrollmentTransport, coordinatorAddress: CoordinatorAddress? = nil,
    replacesKeptAddress: Bool = false, wallClock: any VerifyingClock, signingClock: any SigningClock,
    clockCheck: EnrollmentClockCheck, alertResponseRefused: @escaping @Sendable (UUID, String) -> Void,
    logger: Logger, adoptionLimit: Int = EnrollmentFiles.adoptionLimit
  ) {
    self.stateDirectory = stateDirectory
    self.kind = kind
    self.pin = pin
    self.transport = transport
    self.coordinatorAddress = coordinatorAddress
    self.replacesKeptAddress = replacesKeptAddress
    self.wallClock = wallClock
    self.signingClock = signingClock
    self.clockCheck = clockCheck
    self.alertResponseRefused = alertResponseRefused
    self.logger = logger
    files = EnrollmentFiles(stateDirectory: stateDirectory, adoptionLimit: adoptionLimit)
    catchUpLimit = adoptionLimit / 4 * 3
  }

  /// Takes steps until the device is enrolled, sleeping on `clock` whenever it has to wait.
  package mutating func run(clock: any Clock<Duration>) async throws(DeviceEnrollmentError) {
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
  package mutating func advance() async throws(DeviceEnrollmentError) -> EnrollmentProgress {
    do throws(EnrollmentStop) {
      if let adopted = try await adoptedEnrollment() { return try await finish(adopted) }
      if let request = try fileStep(files.request()) { return try await pursue(request) }
      if let handoff = try fileStep(files.handoff()) { return try await prepare(handoff) }
      if try await isPinned() { return .enrolled }
    } catch {
      switch error {
      case .refused(let reason, let responseRefused, let keepsNodeKey, let detail):
        try await end(
          reason: reason, responseRefused: responseRefused, keepsNodeKey: keepsNodeKey, detail: detail)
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
    // A coordinator holds its trust file once enrolled, so only its pinned id refuses a bundle handed over later.
    if try await isPinned() { throw .refused(reason: "already_enrolled") }
    // The enrollment makes its key only after it took the bundle up. A key there before is no key of its own: one
    // whose pinned id is gone, as when a restored snapshot takes the pin back. It is neither used nor removed.
    if try fileStep(files.takenUpAt()) == nil {
      let software = try fileStep(files.exists(NodeKeyFile.name))
      let hardware = try fileStep(files.exists(HardwareNodeKey.name))
      if software || hardware { throw .refused(reason: "node_key_not_pinned", keepsNodeKey: true) }
    }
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
    let sent = clockCheck.start(on: signingClock)
    switch await transport.send(.authority) {
    case .authority(let key, let prekey, let times):
      try checkClock(sent: sent, answeredAt: clockCheck.elapsed(), times: times)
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
        bundle: bundle, authority: authority, kind: kind, id: handoff.nodeID,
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
    // Before the request, so a request kept always has its address with it.
    if let coordinatorAddress {
      try fileStep(
        files.storeCoordinatorAddress(coordinatorAddress.url.absoluteString, for: pending.requestID))
    }
    try fileStep(files.storeRequest(saved))
    try fileStep(files.remove(EnrollmentFiles.handoffName))
    return .advanced
  }

  /// Logs what the read of the authority showed of the coordinator's clock less this one's, and ends the enrollment,
  /// before a key is made or anything sent, when it is certainly further than the limit: the token's slot stays open
  /// for the same bundle once the clock is set right. An answer without times, or with times no offset fits,
  /// measures nothing, and says so.
  private func checkClock(sent: RawReading, answeredAt: Duration, times: CoordinatorTimes?)
    throws(EnrollmentStop)
  {
    guard let times else {
      logUnmeasured("absent")
      return
    }
    guard
      let offset = EnrollmentClockOffset(authorityExchange(sent: sent, answeredAt: answeredAt, times: times))
    else {
      logUnmeasured("impossible")
      return
    }
    let beyond = offset.isBeyond(clockCheck.limitMilliseconds)
    logger.log(
      level: beyond ? .warning : .info, "enrollment_clock_offset",
      metadata: [
        "offset_milliseconds": "\(offset.offsetMilliseconds)",
        "bound_milliseconds": "\(offset.boundMilliseconds)",
        "limit_milliseconds": "\(clockCheck.limitMilliseconds)",
      ])
    if beyond { throw .refused(reason: "clock_offset_exceeded") }
  }

  private func logUnmeasured(_ reason: String) {
    logger.info("enrollment_clock_unmeasured", metadata: ["reason": "\(reason)"])
  }

  /// The node key held as `storage` asks, made by this process. A key left by a step a restart cut short is used
  /// again. A Secure Enclave that stopped the process while making a key is not asked again.
  private func nodeKey(_ storage: KeyStorage) throws(EnrollmentStop) -> any CompositeSigningKey {
    switch storage {
    case .software:
      // Once enrolled the node takes a Secure Enclave key file as its key, whatever else is there.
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
        try replaceKeptAddress(for: pending)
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
      try replaceKeptAddress(for: pending)
      let replyKey = try fileStep(files.replyKey())
      do {
        catchUp = (try pending.open(response, replyKey: replyKey, clock: wallClock), [])
      } catch {
        throw Self.refusal(error)
      }
      return try await catchUpChain(pending: pending)
    case .waiting:
      try replaceKeptAddress(for: pending)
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

  /// Keeps `coordinatorAddress` for `pending`, once, when it is to replace the address kept: the coordinator there
  /// holds the request or answered it. A refusal ends the enrollment, and with it the address kept, or is a failure
  /// waited out as one that cannot be reached is, which shows nothing of the request.
  private mutating func replaceKeptAddress(for pending: PendingEnrollment) throws(EnrollmentStop) {
    guard replacesKeptAddress, !keptAddressReplaced, let coordinatorAddress else { return }
    try fileStep(files.storeCoordinatorAddress(coordinatorAddress.url.absoluteString, for: pending.requestID))
    keptAddressReplaced = true
  }

  /// Asks the directory for the rosters after the newest received, signed by the new key, until the chain reaches
  /// the roster the response names; then checks the chain and keeps what is adopted. A coordinator that answers
  /// with nothing new leaves the chain short, which the checks refuse. An outage waits with what was received so far.
  private mutating func catchUpChain(pending: PendingEnrollment) async throws(EnrollmentStop)
    -> EnrollmentProgress
  {
    while let held = catchUp {
      // Read unverified, only to choose what to ask for next: the chain is verified whole before anything is kept.
      let places = held.rosters.compactMap(Self.place)
      let newest = places.last?.version ?? 0
      if newest < held.response.rosterVersion {
        let signer = RosterKeySigner(
          id: pending.claim.id, key: try enrollingKey(), fleetID: pending.claim.fleetID, clock: signingClock)
        let request: SignedObject
        do {
          request = try signer.sign(
            .directoryRequest, body: DirectoryRequestBody(), rosterVersion: newest,
            epoch: places.map(\.epoch).max() ?? 0, lifetime: Self.directoryRequestLifetime,
            audience: JobObjects.audience(for: .directoryRequest))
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
        let newer = (delivered?.rosters ?? []).filter { (Self.place($0)?.version ?? 0) > newest }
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
      throw Self.refusal(error)
    }
    let trust: Data
    do {
      trust = try FleetTrustFile.encode(adoption.trust)
    } catch {
      throw .local(.enrollment(.malformed(path: FleetTrustFile.path(in: stateDirectory))))
    }
    try requireHeldTrust(is: trust)
    try fileStep(
      files.storeAdopted(
        AdoptedEnrollment(
          trust: trust, nodeID: adoption.id, requestID: pending.requestID,
          rosters: adoption.rosters.map(\.encoded))))
    catchUp = nil
    return .advanced
  }

  /// A device that holds a trust already, as a coordinator does, enrolls only into that trust.
  private func requireHeldTrust(is adopted: Data) throws(EnrollmentStop) {
    guard let held = try heldTrust() else { return }
    guard (try? FleetTrustFile.encode(held)) == adopted else {
      throw .refused(reason: "fleet_trust_mismatch", responseRefused: true)
    }
  }

  /// A response or chain that needs a newer engine means an outdated binary, not an altered answer: no alert.
  private static func refusal(_ error: EnrollmentResponseRejection) -> EnrollmentStop {
    if case .roster(let rejection) = error, case .engineTooOld = rejection {
      return .refused(reason: error.reason, detail: rejection.detail)
    }
    return .refused(reason: error.reason, responseRefused: true)
  }

  /// Where the roster `encoded` carries puts itself in the chain, unverified. A roster whose minimum engine version
  /// this engine refuses is placed by those members alone, since a newer engine may write the rest in ways this one
  /// cannot decode: the chain's checks then report it, after its signatures, rather than catch-up dropping it.
  private static func place(_ encoded: Data) -> (version: UInt64, epoch: UInt64)? {
    guard let object = try? SignedObject(parsing: encoded) else { return nil }
    do {
      try RosterVerifier.checkMinimumEngineVersion(of: object.body, engine: .engine)
    } catch {
      return ClaimedPlace(body: object.body).map { ($0.version, $0.epoch) }
    }
    return (try? StrictJSONBody.decode(RosterDocument.self, from: object.body)).map { ($0.version, $0.epoch) }
  }

  /// The key the request was made with: the Secure Enclave's when its file is there.
  private func enrollingKey() throws(EnrollmentStop) -> any CompositeSigningKey {
    do {
      return try NodeKey.load(in: stateDirectory)
    } catch {
      throw .local(.identity(error))
    }
  }

  // MARK: Adopting

  /// What was adopted, if kept. Once an id is pinned the enrollment cannot end, so a damaged file stops the device.
  private func adoptedEnrollment() async throws(EnrollmentStop) -> AdoptedEnrollment? {
    do {
      return try files.adopted()
    } catch {
      if case .malformed = error, try await !isPinned() {
        throw .refused(reason: "enrollment_state_malformed")
      }
      throw .local(.enrollment(error))
    }
  }

  private func heldTrust() throws(EnrollmentStop) -> FleetTrust? {
    do {
      return try pin.heldTrust()
    } catch {
      throw .local(error)
    }
  }

  private func isPinned() async throws(EnrollmentStop) -> Bool {
    do {
      return try await pin.isPinned()
    } catch {
      throw .local(error)
    }
  }

  /// Writes what the checks passed, in order: the pinned id with what the device keeps of the adoption, then the
  /// trust file unless the device holds its trust already, then removes the enrollment's files. Each write is skipped
  /// when a restart finds it done.
  private func finish(_ adopted: AdoptedEnrollment) async throws(EnrollmentStop) -> EnrollmentProgress {
    let trust: FleetTrust
    do {
      trust = try FleetTrustFile.decode(adopted.trust)
    } catch {
      throw .local(.enrollment(.malformed(path: files.path(EnrollmentFiles.adoptedName))))
    }
    if try await !isPinned() {
      try await pin.pin(adopted, key: try enrollingKey(), under: trust)
      return .advanced
    }
    guard let held = try heldTrust() else {
      do {
        try FleetTrustFile.create(trust, in: stateDirectory)
      } catch {
        throw .local(.trust(error))
      }
      return .advanced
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

  // MARK: Ending

  /// Ends a refused enrollment: removes everything it made, node key included, since it never pinned it.
  private mutating func end(
    reason: String, responseRefused: Bool, keepsNodeKey: Bool, detail: String?
  ) async throws(DeviceEnrollmentError) {
    let requestID = (try? files.request()).flatMap { try? PendingEnrollment(restoring: $0) }?.requestID
    if responseRefused, let requestID {
      alertResponseRefused(requestID, reason)
    }
    // A pinned id keeps its key whatever happens to the files around it.
    let pinned = try await pin.isPinned()
    do {
      try files.removeAll(nodeKeys: !pinned && !keepsNodeKey)
    } catch {
      throw .enrollment(error)
    }
    var metadata: Logger.Metadata = [
      "reason": "\(reason)", "request_id": "\(requestID?.lowercased ?? "none")",
    ]
    if let detail { metadata["detail"] = "\(detail)" }
    logger.error("enrollment_failed", metadata: metadata)
    awaitingLogged = false
    startLogged = false
    catchUp = nil
    keptAddressReplaced = false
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

extension UUID {
  /// The UUID as the API writes it: lowercase, with hyphens.
  fileprivate var lowercased: String { uuidString.lowercased() }
}

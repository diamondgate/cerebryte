import CerebryteEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// What a device's `enroll` command hands its service: the bundle, the node id its token grants, how the node key is
/// to be held, and whether the words are compared at this device's own console. It holds the token, so it is
/// a secret until the request is made.
public struct EnrollmentHandoff: Codable, Equatable, Sendable {
  public let bundle: String
  public let nodeID: String
  public let keyStorage: KeyStorage
  public let confirmedAtConsole: Bool

  public init(bundle: String, nodeID: String, keyStorage: KeyStorage, confirmedAtConsole: Bool) {
    self.bundle = bundle
    self.nodeID = nodeID
    self.keyStorage = keyStorage
    self.confirmedAtConsole = confirmedAtConsole
  }

  enum CodingKeys: String, CodingKey {
    case bundle
    case nodeID = "node_id"
    case keyStorage = "key_storage"
    case confirmedAtConsole = "confirmed_at_console"
  }
}

/// What the device adopted, kept once every check passed and before anything else is written, so a restart
/// finishes the writes: the fleet trust in the encoding of `fleet-trust.json`, the id, and the verified chain.
package struct AdoptedEnrollment: Codable {
  package var trust: Data
  package var nodeID: String
  package var requestID: UUID
  package var rosters: [Data]

  enum CodingKeys: String, CodingKey {
    case trust
    case nodeID = "node_id"
    case requestID = "request_id"
    case rosters
  }
}

/// Why an enrollment file could not be used.
public enum EnrollmentFileError: Error, Equatable, Sendable, CustomStringConvertible {
  case storage(StorageError)
  /// Not a file the enrollment wrote: damaged, or put there.
  case malformed(path: String)
  /// The state directory holds a fleet trust file: the worker is enrolled already.
  case enrolled
  /// A bundle was handed over already, and its enrollment has not ended.
  case underWay
  /// What was adopted is larger than the adoption file may be.
  case tooLarge(path: String)

  public var description: String {
    switch self {
    case .storage(let error): "enrollment state: \(error)"
    case .malformed(let path): "\(path) is not a file this device's enrollment wrote"
    case .enrolled: "this state directory is enrolled already"
    case .underWay: "an enrollment is under way in this state directory; see the service's log"
    case .tooLarge(let path): "what was adopted is larger than \(path) may be"
    }
  }
}

/// The files an enrollment keeps in the device's state directory while it runs (docs/spec/worker.md, "Enrollment";
/// a coordinator keeps the same). Each is written whole, and all but an operator device's coordinator address are
/// never replaced, so which of them exist says how far it got, and a restart resumes from there.
/// All are mode 0600 and none is in the device's database, whose snapshots would keep them. They are removed once
/// the device is enrolled, or when the enrollment fails.
public struct EnrollmentFiles: Sendable {
  /// The handoff from `enroll`, holding the token: removed once the request is made.
  public static let handoffName = "enrollment-bundle.json"
  /// When the device's service first took the bundle up, which the token's window runs from.
  static let takenUpName = "enrollment-taken-up.json"
  /// The X-Wing reply key the response is sealed to.
  static let replyKeyName = "enrollment-reply-key"
  /// Written before the Secure Enclave is asked for a key, so a process the attempt stopped does not try again.
  static let hardwareAttemptName = "enrollment-hardware-key-attempt"
  /// The request as made: ``PendingEnrollment/saved()``.
  static let requestName = "enrollment-request.json"
  /// The coordinator address an operator device sends its request to, with the request's id, kept just before the
  /// request and replaced by a given address that answers about it, so `enroll` resumed sends there again.
  static let coordinatorName = "enrollment-coordinator.json"
  /// When the coordinator took the request: the words can be compared from then on.
  static let sentName = "enrollment-sent.json"
  package static let adoptedName = "enrollment-adopted.json"

  private static let replyKeyFile = TaggedKeyFile<PrekeyPrivateKey>(
    tag: Data("cerebryte-enrollment-reply-key-v1\n".utf8))
  private static let smallLimit = 64 << 10
  private static let requestLimit = 1 << 20
  /// The largest the adoption file may be: about 192 rosters at their largest, which it holds base64-encoded; real
  /// rosters are a few kilobytes.
  package static let adoptionLimit = 256 << 20

  let stateDirectory: String
  /// The largest the adoption file may be, written or read.
  let adoptionLimit: Int

  public init(stateDirectory: String) {
    self.init(stateDirectory: stateDirectory, adoptionLimit: Self.adoptionLimit)
  }

  init(stateDirectory: String, adoptionLimit: Int) {
    self.stateDirectory = stateDirectory
    self.adoptionLimit = adoptionLimit
  }

  func path(_ name: String) -> String { "\(stateDirectory)/\(name)" }

  // MARK: The handoff

  /// Hands `handoff` to the service that enrolls: refused when an enrollment is under way, or, if
  /// `trustMeansEnrolled`, when the directory holds a fleet trust file, which a worker's enrollment writes. A
  /// coordinator holds its trust file before it enrolls; its service refuses a bundle once it is enrolled.
  public func handOff(
    _ handoff: EnrollmentHandoff, trustMeansEnrolled: Bool = true
  ) throws(EnrollmentFileError) {
    do {
      try OwnerOnlyPath.checkDirectory(stateDirectory)
    } catch {
      throw .storage(error)
    }
    if trustMeansEnrolled, try exists(FleetTrustFile.name) { throw .enrolled }
    if try exists(Self.requestName) { throw .underWay }
    do {
      try OwnerOnlyPath.writeNew(path(Self.handoffName), contents: try Self.encode(handoff))
    } catch let error as StorageError {
      if case .io(_, errno: EEXIST) = error { throw .underWay }
      throw .storage(error)
    } catch {
      throw .malformed(path: path(Self.handoffName))
    }
  }

  func handoff() throws(EnrollmentFileError) -> EnrollmentHandoff? {
    try decoded(EnrollmentHandoff.self, Self.handoffName, limit: Self.smallLimit)
  }

  // MARK: Stages

  func request() throws(EnrollmentFileError) -> Data? { try read(Self.requestName, limit: Self.requestLimit) }

  func storeRequest(_ saved: Data) throws(EnrollmentFileError) { try write(saved, Self.requestName) }

  /// The coordinator address kept for the request kept, as written and not checked; nil when none is kept for it:
  /// none at all, as by an enrollment that began before addresses were kept, one kept for another request, or no
  /// request kept, or none this device could restore.
  public func coordinatorAddress() throws(EnrollmentFileError) -> String? {
    guard let saved = try request(), let pending = try? PendingEnrollment(restoring: saved),
      let kept = try decoded(KeptCoordinator.self, Self.coordinatorName, limit: Self.smallLimit),
      pending.requestID == kept.requestID
    else { return nil }
    return kept.coordinator
  }

  /// The coordinator address the bundle handed over names; nil when none is handed over, or its bundle does not
  /// parse, which ends the enrollment before anything is sent.
  public func handedOffAddressHint() throws(EnrollmentFileError) -> String? {
    guard let handoff = try handoff() else { return nil }
    return try? EnrollmentBundle(parsing: handoff.bundle).addressHint
  }

  /// Keeps `address` for the request `requestID`, in place of any address kept before, as one write.
  func storeCoordinatorAddress(_ address: String, for requestID: UUID) throws(EnrollmentFileError) {
    let name = path(Self.coordinatorName)
    let encoded = try Self.encoded(KeptCoordinator(coordinator: address, requestID: requestID), name: name)
    do {
      try OwnerOnlyPath.replace(name, contents: encoded)
    } catch {
      throw .storage(error)
    }
  }

  func sentAt() throws(EnrollmentFileError) -> Int64? {
    try decoded(SentRequest.self, Self.sentName, limit: Self.smallLimit)?.sentAt
  }

  func markSent(at time: Int64) throws(EnrollmentFileError) {
    try write(try Self.encoded(SentRequest(sentAt: time), name: path(Self.sentName)), Self.sentName)
  }

  func takenUpAt() throws(EnrollmentFileError) -> Int64? {
    try decoded(TakenUp.self, Self.takenUpName, limit: Self.smallLimit)?.takenUpAt
  }

  func markTakenUp(at time: Int64) throws(EnrollmentFileError) {
    try write(try Self.encoded(TakenUp(takenUpAt: time), name: path(Self.takenUpName)), Self.takenUpName)
  }

  func adopted() throws(EnrollmentFileError) -> AdoptedEnrollment? {
    try decoded(AdoptedEnrollment.self, Self.adoptedName, limit: adoptionLimit)
  }

  /// Keeps what was adopted; refused, writing nothing, when it is larger than the file may be.
  func storeAdopted(_ adopted: AdoptedEnrollment) throws(EnrollmentFileError) {
    let encoded = try Self.encoded(adopted, name: path(Self.adoptedName))
    guard encoded.count <= adoptionLimit else { throw .tooLarge(path: path(Self.adoptedName)) }
    try write(encoded, Self.adoptedName)
  }

  func hardwareKeyAttempted() throws(EnrollmentFileError) -> Bool { try exists(Self.hardwareAttemptName) }

  func markHardwareKeyAttempt() throws(EnrollmentFileError) { try write(Data(), Self.hardwareAttemptName) }

  /// The reply key, created on first use and the same key after a restart. Only a file that is not a reply key, by
  /// its tag or length, is malformed; one this process cannot read or write is a storage failure.
  func replyKey() throws(EnrollmentFileError) -> PrekeyPrivateKey {
    let path = path(Self.replyKeyName)
    do {
      do {
        return try Self.replyKeyFile.load(at: path)
      } catch .io(errno: ENOENT) {
        do {
          return try Self.replyKeyFile.create(at: path)
        } catch .alreadyExists {
          return try Self.replyKeyFile.load(at: path)
        }
      }
    } catch {
      switch error {
      case .malformed: throw .malformed(path: path)
      case .insecurePermissions: throw .storage(.insecurePermissions(path: path))
      case .wrongOwner: throw .storage(.wrongOwner(path: path))
      case .notARegularFile: throw .storage(.notARegularFile(path: path))
      case .alreadyExists: throw .storage(.io(path: path, errno: EEXIST))
      case .io(let code): throw .storage(.io(path: path, errno: code))
      }
    }
  }

  /// Removes every enrollment file; `nodeKeys` too when the enrollment that made them failed.
  func removeAll(nodeKeys: Bool) throws(EnrollmentFileError) {
    // The time first, so a stop partway never leaves it to start the window of the next bundle.
    var names = [
      Self.takenUpName, Self.handoffName, Self.replyKeyName, Self.hardwareAttemptName, Self.requestName,
      Self.coordinatorName, Self.sentName, Self.adoptedName,
    ]
    if nodeKeys { names += [NodeKeyFile.name, HardwareNodeKey.name] }
    for name in names { try remove(name) }
  }

  func remove(_ name: String) throws(EnrollmentFileError) {
    guard unlink(path(name)) == 0 || errno == ENOENT else {
      throw .storage(.io(path: path(name), errno: errno))
    }
  }

  // MARK: Reading and writing

  private struct SentRequest: Codable {
    var sentAt: Int64

    enum CodingKeys: String, CodingKey { case sentAt = "sent_at" }
  }

  private struct KeptCoordinator: Codable {
    var coordinator: String
    var requestID: UUID

    enum CodingKeys: String, CodingKey {
      case coordinator
      case requestID = "request_id"
    }
  }

  private struct TakenUp: Codable {
    var takenUpAt: Int64

    enum CodingKeys: String, CodingKey { case takenUpAt = "taken_up_at" }
  }

  package func exists(_ name: String) throws(EnrollmentFileError) -> Bool {
    var info = stat()
    if lstat(path(name), &info) == 0 { return true }
    guard errno == ENOENT else { throw .storage(.io(path: path(name), errno: errno)) }
    return false
  }

  private func read(_ name: String, limit: Int) throws(EnrollmentFileError) -> Data? {
    let contents: Data?
    do {
      contents = try OwnerOnlyPath.contents(of: path(name), limit: limit)
    } catch .io(path: _, errno: ENOENT) {
      return nil
    } catch {
      throw .storage(error)
    }
    guard let contents else { throw .malformed(path: path(name)) }
    return contents
  }

  private func decoded<T: Codable>(_ type: T.Type, _ name: String, limit: Int) throws(EnrollmentFileError)
    -> T?
  {
    guard let contents = try read(name, limit: limit) else { return nil }
    guard let value = try? StrictJSONBody.decode(type, from: contents) else {
      throw .malformed(path: path(name))
    }
    return value
  }

  private func write(_ contents: Data, _ name: String) throws(EnrollmentFileError) {
    do {
      try OwnerOnlyPath.writeNew(path(name), contents: contents)
    } catch {
      throw .storage(error)
    }
  }

  private static func encoded(_ value: some Encodable, name: String) throws(EnrollmentFileError) -> Data {
    do {
      return try encode(value)
    } catch {
      throw .malformed(path: name)
    }
  }

  private static func encode(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
}

/// What `enroll` learns from the device's service after handing it a bundle.
public enum HandoffOutcome: Sendable {
  /// The coordinator holds the request: the operator compares these words with the authority's.
  case sent(requestID: UUID, fingerprint: EnrollmentFingerprint)
  /// The service took the bundle up and ended the enrollment; its log says why (`enrollment_failed`).
  case ended
  /// Nothing took the bundle up within the wait: no service runs on this state directory.
  case notTakenUp
  /// The service made the request, but the coordinator has not taken it within the wait.
  case notSent
}

extension EnrollmentFiles {
  /// Waits up to `timeout` for the service to take up the bundle and the coordinator to hold its request. The words
  /// are computed here from the request kept, public keys only, so they are never written anywhere.
  public func awaitRequest(
    within timeout: Duration, polling interval: Duration, clock: some Clock<Duration>
  ) async -> HandoffOutcome {
    let deadline = clock.now.advanced(by: timeout)
    while true {
      let handedOver = (try? exists(Self.handoffName)) ?? false
      let requested = (try? exists(Self.requestName)) ?? false
      if requested, (try? exists(Self.sentName)) ?? false {
        guard let saved = try? request(), let pending = try? PendingEnrollment(restoring: saved) else {
          return .ended
        }
        return .sent(requestID: pending.requestID, fingerprint: pending.fingerprint)
      }
      if !handedOver, !requested { return .ended }
      guard clock.now < deadline else { return requested ? .notSent : .notTakenUp }
      do {
        try await clock.sleep(for: interval)
      } catch {
        return requested ? .notSent : .notTakenUp
      }
    }
  }
}

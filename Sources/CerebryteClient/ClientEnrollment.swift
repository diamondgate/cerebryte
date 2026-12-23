import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// An operator device enrolling as a client (docs/spec/enrollment.md): the steps a node takes, through the same
/// ceremony, claiming an `operator-device`. Its identity key is made in the Secure Enclave unless the handoff says
/// software, which the request records, so the ceiling applies; it has no presence key. Once every check passed, the
/// id is pinned in `client.sqlite` with the key and the chain adopted, and the trust file is written.
public struct ClientEnrollment {
  public static let pollInterval = DeviceEnrollment.pollInterval
  /// How far either way the client's clock may be from the coordinator's for it to enroll: a worker's default refuse
  /// limit.
  public static let defaultClockOffsetLimitMilliseconds: Int64 = 5_000

  private var enrollment: DeviceEnrollment

  /// - Parameters:
  ///   - coordinatorAddress: the address `transport` reaches, kept with the request so `enroll` resumed sends
  ///     there again.
  ///   - replacesKeptAddress: whether `coordinatorAddress` replaces the address kept with the request once the
  ///     coordinator there holds or answers it: when the operator gave it.
  ///   - monotonic: the clock the read of the authority is timed on, which measures the clock offset.
  ///   - clockOffsetLimitMilliseconds: past it, certainly, the enrollment ends before anything is sent.
  public init(
    stateDirectory: String, database: Database, transport: any EnrollmentTransport,
    coordinatorAddress: CoordinatorAddress, replacesKeptAddress: Bool = false,
    wallClock: any VerifyingClock & SigningClock,
    monotonic: any Clock<Duration> = ContinuousClock(),
    clockOffsetLimitMilliseconds: Int64 = defaultClockOffsetLimitMilliseconds,
    logger: Logger
  ) {
    enrollment = DeviceEnrollment(
      stateDirectory: stateDirectory, kind: .operatorDevice,
      pin: ClientPin(
        stateDirectory: stateDirectory, database: database, wallClock: wallClock, logger: logger),
      // A client has no clock guard: it judges and signs by the one clock.
      transport: transport, coordinatorAddress: coordinatorAddress, replacesKeptAddress: replacesKeptAddress,
      wallClock: wallClock, signingClock: wallClock,
      clockCheck: EnrollmentClockCheck(
        limitMilliseconds: clockOffsetLimitMilliseconds, elapsed: Self.stopwatch(monotonic)),
      alertResponseRefused: { requestID, reason in
        logger.warning(
          "enrollment_response_refused",
          metadata: ["request_id": "\(requestID.uuidString.lowercased())", "reason": "\(reason)"])
      }, logger: logger)
  }

  /// Hands the enrollment a bundle for the identity `id` its token grants: refused while an enrollment is under way,
  /// and once the client holds a trust file.
  public static func handOff(
    bundle: String, id: String, keyStorage: KeyStorage = .hardware, confirmedAtConsole: Bool,
    in stateDirectory: String
  ) throws(EnrollmentFileError) {
    try EnrollmentFiles(stateDirectory: stateDirectory).handOff(
      EnrollmentHandoff(
        bundle: bundle, nodeID: id, keyStorage: keyStorage, confirmedAtConsole: confirmedAtConsole))
  }

  /// The time `clock` has measured since now.
  private static func stopwatch<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
    let start = clock.now
    return { start.duration(to: clock.now) }
  }

  /// Takes steps until the client is enrolled, sleeping on `clock` whenever it has to wait.
  public mutating func run(clock: any Clock<Duration>) async throws(DeviceEnrollmentError) {
    try await enrollment.run(clock: clock)
  }

  /// Takes the next step from what the state directory holds.
  package mutating func advance() async throws(DeviceEnrollmentError) -> EnrollmentProgress {
    try await enrollment.advance()
  }
}

/// Where a client pins its id: `client.sqlite`, with the chain it adopted.
private struct ClientPin: EnrollmentPin {
  let stateDirectory: String
  let database: Database
  let wallClock: any VerifyingClock
  let logger: Logger

  func isPinned() async throws(DeviceEnrollmentError) -> Bool {
    do {
      return try ClientIdentity.pinned(in: database) != nil
    } catch {
      throw .identity(error)
    }
  }

  /// The trust file, once enrollment wrote it.
  func heldTrust() throws(DeviceEnrollmentError) -> FleetTrust? {
    do {
      return try FleetTrustFile.load(from: stateDirectory)
    } catch .missing(path: _) {
      return nil
    } catch {
      throw .trust(error)
    }
  }

  /// Stores the chain, re-checked as the client checks every roster, and pins the id with its key, in one
  /// transaction: the point after which the client is enrolled.
  func pin(_ adopted: AdoptedEnrollment, key: any CompositeSigningKey, under trust: FleetTrust)
    async throws(EnrollmentStop)
  {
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
      let head,
      head.entry(for: .rosterKey(adopted.nodeID))?.identityKey?.rawRepresentation
        == key.publicKey.rawRepresentation
    else { throw .local(.adoption("the key is not the key the roster lists for \(adopted.nodeID)")) }
    let rosters: [VerifiedRoster]
    do {
      rosters = try database.withConnection { connection in
        try connection.transaction {
          let stored = try checked.map { try store.adopt($0, in: connection, at: now) }
          try ClientIdentity.pin(adopted.nodeID, publicKey: key.publicKey, in: connection, at: now)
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
        "identity_id": "\(adopted.nodeID)", "request_id": "\(adopted.requestID.uuidString.lowercased())",
        "roster_version": "\(rosters.last?.rosterVersion ?? 0)",
      ])
  }
}

import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Logging

/// A worker enrolling from a bundle handed over by `cerebryte-worker enroll` (docs/spec/worker.md, "Enrollment"): the
/// device's enrollment, which pins the node id in `worker.sqlite` with the chain it adopted, and writes the trust file.
/// It enrolls only with its clock within its own refuse limit of the coordinator's.
struct WorkerEnrollment {
  static let pollInterval = DeviceEnrollment.pollInterval
  static let tokenWindow = DeviceEnrollment.tokenWindow

  private var enrollment: DeviceEnrollment

  init(
    stateDirectory: String, database: Database, transport: any EnrollmentTransport, clockGuard: ClockGuard,
    clockOffsetRefuseMilliseconds: Int64, alerts: @escaping @Sendable (WorkerAlert) -> Void, logger: Logger,
    adoptionLimit: Int = EnrollmentFiles.adoptionLimit
  ) {
    enrollment = DeviceEnrollment(
      stateDirectory: stateDirectory,
      pin: WorkerPin(
        stateDirectory: stateDirectory, database: database, wallClock: clockGuard.clock, logger: logger),
      transport: transport, wallClock: clockGuard.clock, signingClock: clockGuard.rawClock,
      clockCheck: EnrollmentClockCheck(
        limitMilliseconds: clockOffsetRefuseMilliseconds, elapsed: { clockGuard.elapsed }),
      alertResponseRefused: { alerts(.enrollmentResponseRefused(requestID: $0, reason: $1)) }, logger: logger,
      adoptionLimit: adoptionLimit)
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
    do {
      try await enrollment.run(clock: clock)
    } catch {
      throw WorkerStartupError(error)
    }
  }

  /// Takes the next step from what the state directory holds.
  mutating func advance() async throws(WorkerStartupError) -> EnrollmentProgress {
    do {
      return try await enrollment.advance()
    } catch {
      throw WorkerStartupError(error)
    }
  }
}

/// Where a worker pins its node id: `worker.sqlite`, with the chain it adopted.
private struct WorkerPin: EnrollmentPin {
  let stateDirectory: String
  let database: Database
  let wallClock: any VerifyingClock
  let logger: Logger

  func isPinned() async throws(DeviceEnrollmentError) -> Bool {
    do {
      return try NodeIdentity.pinnedNode(in: database) != nil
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

  /// Stores the chain, re-checked as the node checks every roster, and pins the id with the node key, in one
  /// transaction: the point after which the worker is enrolled. An identity that may route as the coordinator is
  /// refused: a worker is never the coordinator (docs/spec/enrollment.md, "The coordinator").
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
    else { throw .local(.adoption("the node key is not the key the roster lists for \(adopted.nodeID)")) }
    guard
      GrantEvaluator(roster: head).holds(.nodeRoute, by: adopted.nodeID, evidence: .none, at: now) != .allowed
    else { throw .refused(reason: "node_route_held") }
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
    // The bundle carries no relay mark: the roster adopted is where the worker learns its marks.
    let relay = head.document.identities.first { $0.id == adopted.nodeID }?.relay ?? []
    logger.info(
      "enrollment_completed",
      metadata: [
        "node_id": "\(adopted.nodeID)", "request_id": "\(adopted.requestID.lowercased)",
        "roster_version": "\(rosters.last?.rosterVersion ?? 0)",
        "relay": "\(relay.isEmpty ? "none" : relay.map(\.rawValue).joined(separator: ","))",
      ])
  }
}

extension WorkerStartupError {
  init(_ error: DeviceEnrollmentError) {
    switch error {
    case .trust(let error): self = .trust(error)
    case .identity(let error): self = .identity(error)
    case .enrollment(let error): self = .enrollment(error)
    case .adoption(let error): self = .adoption(error)
    case .stopped: self = .stopped
    }
  }
}

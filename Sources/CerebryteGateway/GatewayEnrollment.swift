import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging

/// A gateway enrolling as a node from a bundle handed over by `cerebryte-gateway enroll` (docs/spec/gateway.md, "The
/// gateway node"): a worker's steps, under development trust only, and pinning only an identity that may serve the
/// model service and nothing else. Its clock must be within its own refuse limit of the coordinator's.
struct GatewayEnrollment {
  private var enrollment: DeviceEnrollment

  init(
    stateDirectory: String, database: Database, transport: any EnrollmentTransport, clockGuard: ClockGuard,
    clockOffsetRefuseMilliseconds: Int64, alerts: AlertSink, logger: Logger,
    adoptionLimit: Int = EnrollmentFiles.adoptionLimit
  ) {
    enrollment = DeviceEnrollment(
      stateDirectory: stateDirectory,
      pin: GatewayPin(
        stateDirectory: stateDirectory, database: database, wallClock: clockGuard.clock, logger: logger),
      transport: transport, wallClock: clockGuard.clock, signingClock: clockGuard.rawClock,
      clockCheck: EnrollmentClockCheck(
        limitMilliseconds: clockOffsetRefuseMilliseconds, elapsed: { clockGuard.elapsed }),
      alertResponseRefused: { requestID, reason in
        alerts.raise(
          .enrollmentResponseRefused,
          ["request_id": "\(requestID.uuidString.lowercased())", "reason": "\(reason)"])
      }, logger: logger, adoptionLimit: adoptionLimit)
  }

  /// Whether the gateway in `stateDirectory` enrolls before it runs: an adoption is still being written, or neither a
  /// node id is pinned nor a trust file is there. A directory holding only one of the two never enrolls.
  static func isNeeded(stateDirectory: String, database: Database) throws(GatewayStartupError) -> Bool {
    let files = EnrollmentFiles(stateDirectory: stateDirectory)
    let adopting: Bool
    let trusted: Bool
    do {
      adopting = try files.exists(EnrollmentFiles.adoptedName)
      trusted = try files.exists(FleetTrustFile.name)
    } catch {
      throw .enrollment(error)
    }
    let pinned: Bool
    do {
      pinned = try GatewayIdentity.pinnedNode(in: database) != nil
    } catch {
      throw .identity(error)
    }
    return adopting || (!pinned && !trusted)
  }

  /// Takes steps until the gateway is enrolled, sleeping on `clock` whenever it has to wait.
  mutating func run(clock: any Clock<Duration>) async throws(GatewayStartupError) {
    do {
      try await enrollment.run(clock: clock)
    } catch {
      throw GatewayStartupError(error)
    }
  }

  /// Takes the next step from what the state directory holds.
  mutating func advance() async throws(GatewayStartupError) -> EnrollmentProgress {
    do {
      return try await enrollment.advance()
    } catch {
      throw GatewayStartupError(error)
    }
  }
}

/// Where a gateway pins its node id: `gateway.sqlite`, with the chain it adopted.
struct GatewayPin: EnrollmentPin {
  let stateDirectory: String
  let database: Database
  let wallClock: any VerifyingClock
  let logger: Logger

  func isPinned() async throws(DeviceEnrollmentError) -> Bool {
    do {
      return try GatewayIdentity.pinnedNode(in: database) != nil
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
  /// transaction: the point after which the gateway is enrolled. Refused, before anything is stored, under production
  /// trust (`production_trust`), and for an identity whose standing in the chain's head is not
  /// ``GatewayStanding/serving``, by the standing's token.
  func pin(_ adopted: AdoptedEnrollment, key: any CompositeSigningKey, under trust: FleetTrust)
    async throws(EnrollmentStop)
  {
    guard DevelopmentTrust.holds(trust) else { throw .refused(reason: DevelopmentTrust.refusal) }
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
    let standing = GatewayStanding(
      of: adopted.nodeID, key: key.publicKey.rawRepresentation, in: head, on: wallClock)
    guard standing == .serving else { throw .refused(reason: standing.rawValue) }
    let rosters: [VerifiedRoster]
    do {
      rosters = try database.withConnection { connection in
        try connection.transaction {
          let stored = try checked.map { try store.adopt($0, in: connection, at: now) }
          try GatewayIdentity.pin(adopted.nodeID, publicKey: key.publicKey, in: connection, at: now)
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
        "node_id": "\(adopted.nodeID)", "request_id": "\(adopted.requestID.uuidString.lowercased())",
        "roster_version": "\(rosters.last?.rosterVersion ?? 0)",
      ])
  }
}

/// The one trust a gateway runs under for now: a development fleet's (docs/spec/gateway.md, "The gateway node").
enum DevelopmentTrust {
  /// The token of a refusal for any other trust.
  static let refusal = "production_trust"

  static func holds(_ trust: FleetTrust) -> Bool {
    guard case .insecureDevelopment = trust.rosters else { return false }
    return true
  }
}

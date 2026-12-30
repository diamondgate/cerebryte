import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Darwin
import Foundation
import Logging

/// Why the gateway does not start (docs/operations.md, "Model gateway state"). ``reason`` is the token
/// `gateway_start_refused` logs; none is ever a reason the gateway answers a request with.
public enum GatewayStartupError: Error, Equatable, Sendable, CustomStringConvertible {
  /// The fleet trust file, or the roster held, is not a development fleet's.
  case productionTrust
  case trust(FleetTrustFileError)
  /// The state directory or its database could not be used.
  case storage(StorageError)
  /// The clock guard could not be made on the database.
  case clock(String)
  case enrollment(EnrollmentFileError)
  case identity(NodeIdentityError)
  /// The chain an enrollment adopted could not be stored; the next start tries again.
  case adoption(String)
  /// Stopped before the gateway was enrolled; the next start resumes the enrollment.
  case stopped
  /// The roster chain stored failed re-verification, or could not be read.
  case roster(RosterLoadError)
  /// The roster held does not let the gateway serve.
  case standing(GatewayStanding)
  case setting(GatewaySettingOutOfRange)
  /// An operation of the API was registered that the gateway's table does not list: a build defect.
  case handlers(String)
  /// No credential to send to the provider, or one that cannot be read.
  case credential(CredentialReadError)
  /// Core dumps could not be turned off, so a dump could hold the credential.
  case coreDumps(errno: Int32)
  /// `CFNETWORK_DIAGNOSTICS` is set, so CFNetwork could log the credential's header.
  case networkDiagnostics
  /// `SWIFT_DETERMINISTIC_HASHING` is set, so hashes are the same in every run and a client could choose member
  /// names that collide.
  case deterministicHashing
  /// The metrics scrape listener was configured and failed, such as on an address it cannot bind: a scrape that
  /// never answers would go unnoticed.
  case metricsListener(String)

  public var reason: String {
    switch self {
    case .productionTrust: DevelopmentTrust.refusal
    case .trust: "trust_unreadable"
    case .storage: "storage_unavailable"
    case .clock: "clock_unavailable"
    case .enrollment: "enrollment_unreadable"
    case .identity(.notEnrolled): "not_enrolled"
    case .identity(.keyNotPinned): "key_not_pinned"
    case .identity: "key_unreadable"
    case .adoption: "adoption_failed"
    case .stopped: "stopped"
    case .roster: "roster_unverified"
    case .standing(let standing): standing.rawValue
    case .setting: "setting_out_of_range"
    case .handlers: "unlisted_operation"
    case .credential(let error): error.reason
    case .coreDumps: "core_dumps_on"
    case .networkDiagnostics: "network_diagnostics_on"
    case .deterministicHashing: "deterministic_hashing_on"
    case .metricsListener: "metrics_listener_failed"
    }
  }

  /// The refusal as an operator reads it: its reason, then what was refused.
  public var description: String {
    switch self {
    case .productionTrust: "\(reason): the gateway runs only in a development fleet for now"
    case .trust(let error): "\(reason): \(error)"
    case .storage(let error): "\(reason): gateway database: \(error)"
    case .clock(let error), .adoption(let error), .handlers(let error), .metricsListener(let error):
      "\(reason): \(error)"
    case .enrollment(let error): "\(reason): \(error)"
    case .identity(.notEnrolled):
      "\(reason): this state directory has a trust file but no node id; enroll into a new, empty state directory"
    case .identity(let error): "\(reason): node identity: \(error)"
    case .stopped: "\(reason): stopped before the gateway was enrolled"
    case .roster(let error): "\(reason): stored \(error); see docs/operations.md, \"Model gateway state\""
    case .standing:
      "\(reason): the roster held does not let this gateway serve; see docs/spec/gateway.md, \"The gateway node\""
    case .setting(let error): "\(reason): \(error)"
    case .credential(let error): "\(error)"
    case .coreDumps(let code): "\(reason): setrlimit(RLIMIT_CORE) failed with errno \(code)"
    case .networkDiagnostics:
      "\(reason): \(GatewayStartup.networkDiagnostics) is set, and CFNetwork could log the credential: unset it"
    case .deterministicHashing:
      "\(reason): \(GatewayStartup.deterministicHashing) is set, so a request's member names could be chosen to collide: unset it"
    }
  }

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

/// The gateway's state as a start opens it (docs/spec/gateway.md, "The gateway node"), in order: the trust file, which
/// must be a development fleet's, before anything else is opened; the database and the clock guard on it; then, once
/// enrolled, the pinned identity, the roster chain re-verified from version 1, which must have been accepted under the
/// development key, and the gateway's standing in it, which must be serving.
package enum GatewayStartup {
  /// What a start does before it reads the credential: core dumps off, no CFNetwork diagnostics, which can log
  /// the headers a request carries, the credential's among them, and no fixed hash seed, under which a client could
  /// choose member names whose hashes collide and make checking a request slow.
  static func harden(environment: [String: String] = ProcessInfo.processInfo.environment)
    throws(GatewayStartupError)
  {
    try disableCoreDumps()
    guard environment[networkDiagnostics] == nil else { throw .networkDiagnostics }
    guard environment[deterministicHashing] == nil else { throw .deterministicHashing }
  }

  /// The variable that turns CFNetwork's diagnostic logging on.
  static let networkDiagnostics = "CFNETWORK_DIAGNOSTICS"
  /// The variable that gives Swift's hashing the same seed in every run.
  static let deterministicHashing = "SWIFT_DETERMINISTIC_HASHING"

  /// Turns core dumps off for the process, so no dump of it holds the credential: its soft and hard limits both 0,
  /// set through `setting`, `setrlimit` but in tests.
  package static func disableCoreDumps(
    setting: (Int32, UnsafePointer<rlimit>) -> Int32 = { setrlimit($0, $1) }
  ) throws(GatewayStartupError) {
    var none = rlimit(rlim_cur: 0, rlim_max: 0)
    guard setting(RLIMIT_CORE, &none) == 0 else { throw .coreDumps(errno: errno) }
  }

  /// The trust file, when there is one, refused unless a development fleet's.
  static func developmentTrust(in stateDirectory: String) throws(GatewayStartupError) -> FleetTrust? {
    let trust: FleetTrust
    do {
      trust = try FleetTrustFile.load(from: stateDirectory)
    } catch .missing(path: _) {
      return nil
    } catch {
      throw .trust(error)
    }
    guard DevelopmentTrust.holds(trust) else { throw .productionTrust }
    return trust
  }

  /// Refuses production trust, then opens `gateway.sqlite` and the clock guard on it.
  static func open(stateDirectory: String, clocks: NodeClocks) throws(GatewayStartupError) -> (
    database: Database, clockGuard: ClockGuard
  ) {
    _ = try developmentTrust(in: stateDirectory)
    let database: Database
    do {
      database = try StateDatabase.open(
        GatewayDatabase.kind, in: stateDirectory, at: wholeSeconds(clocks.system.now()))
    } catch {
      throw .storage(error)
    }
    do {
      return (database, try clocks.clockGuard(on: database))
    } catch {
      throw .clock("\(error)")
    }
  }

  /// What an enrolled gateway runs as and judges by.
  struct Loaded {
    let identity: GatewayIdentity
    let roster: GatewayRoster
    let standing: GatewayStanding
  }

  /// Loads the enrolled gateway's identity and roster, refused unless under development trust and serving.
  static func load(
    stateDirectory: String, database: Database, clockGuard: ClockGuard, metrics: MetricRegistry,
    logger: Logger
  ) throws(GatewayStartupError) -> Loaded {
    guard let trust = try developmentTrust(in: stateDirectory) else { throw .identity(.notEnrolled) }
    let identity: GatewayIdentity
    do {
      identity = try GatewayIdentity.load(stateDirectory: stateDirectory, database: database)
    } catch {
      throw .identity(error)
    }
    let roster = try GatewayRoster(
      database: database, trust: trust, identity: identity.session, clock: clockGuard.clock,
      signingClock: clockGuard.rawClock, metrics: metrics, logger: logger)
    let head = roster.held.head
    // Defence in depth: the trust file is a development fleet's, checked above, and its verifier accepts every roster
    // of the chain under the development key, so this cannot fire under the current verifier.
    guard head.acceptedUnderDevelopmentKey else { throw .productionTrust }
    let standing = GatewayStanding(
      of: identity.nodeID, key: identity.signingKey.publicKey.rawRepresentation, in: head,
      on: clockGuard.clock)
    guard standing == .serving else { throw .standing(standing) }
    return Loaded(identity: identity, roster: roster, standing: standing)
  }
}

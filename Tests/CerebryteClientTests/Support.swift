import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import CerebryteClient
@testable import CerebryteSessionClient

/// What a test logger was given.
final class CapturedLog: LogHandler, @unchecked Sendable {
  private let entries = Mutex<[(level: Logger.Level, message: String, metadata: Logger.Metadata)]>([])
  var metadata: Logger.Metadata = [:]
  var metadataProvider: Logger.MetadataProvider?
  var logLevel: Logger.Level = .trace

  var all: [(level: Logger.Level, message: String, metadata: Logger.Metadata)] { entries.withLock { $0 } }

  /// The entries with this message.
  func entries(_ message: String) -> [(level: Logger.Level, message: String, metadata: Logger.Metadata)] {
    all.filter { $0.message == message }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }

  func log(event: LogEvent) {
    entries.withLock { $0.append((event.level, event.message.description, event.metadata ?? [:])) }
  }

  var logger: Logger { Logger(label: "test") { _ in self } }
}

/// The test fleet at roster version 2, which adds this client, ``client``, an operator device with a software key
/// in the client's state directory, and the coordinator's own identity, ``coordinator``, a node in the built-in
/// `coordinator` role. The client's state directory holds its database, with versions 1 and 2 stored as an
/// enrollment leaves them, its pinned id and key, and the fleet's trust file.
struct ClientFleet {
  static let client = "laptop-2"
  static let coordinator = "coordinator-1"
  /// A model gateway, which ``servingGateway(of:)`` adds.
  static let gateway = "gateway-1"

  let fleet: Fleet
  let directory: TemporaryDirectory
  let database: Database
  let clientKey: SoftwareCompositeSigningKey
  let coordinatorKey: SoftwareCompositeSigningKey
  let gatewayKey: SoftwareCompositeSigningKey
  /// Version 2.
  let roster: VerifiedRoster
  var clock: ManualClock { fleet.clock }

  init() throws {
    fleet = try Fleet()
    directory = try TemporaryDirectory()
    clientKey = try NodeKeyFile.create(at: NodeKeyFile.path(in: directory.path))
    coordinatorKey = try SoftwareCompositeSigningKey()
    gatewayKey = try SoftwareCompositeSigningKey()
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    let clientKey = clientKey
    let coordinatorKey = coordinatorKey
    roster = try fleet.successor(of: fleet.roster) { document in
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
            publicKey: coordinatorKey.publicKey.rawRepresentation, protection: hardware),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)], status: .active,
          expires: nil, capacityCaps: Fleet.defaultCaps),
      ]
    }
    database = try StateDatabase.open(ClientDatabase.kind, in: directory.path, at: Fleet.start)
    try fleet.writeTrustFile(in: directory.path)
    let store = RosterStore(database: database, trust: fleet.fleetTrust, clock: fleet.clock)
    let stored = store.adopt(sequence: [fleet.roster.encoded, roster.encoded], onto: nil)
    #expect(stored.refusal == nil)
    let publicKey = clientKey.publicKey
    try database.withConnection { connection in
      try ClientIdentity.pin(Self.client, publicKey: publicKey, in: connection, at: Fleet.start)
    }
  }

  /// The client's roster as a fresh start of the client loads it.
  func clientRoster(log: CapturedLog = CapturedLog()) throws -> ClientRoster {
    try ClientRoster(
      stateDirectory: directory.path, database: database,
      identity: ClientIdentity.load(stateDirectory: directory.path, database: database), clock: clock,
      logger: log.logger)
  }

  /// The next roster after `current`, with `change` applied.
  func successor(
    of current: VerifiedRoster, _ change: (inout RosterDocument) -> Void
  ) throws -> VerifiedRoster {
    try fleet.successor(of: current, change)
  }

  /// `current` with ``gateway`` added: a node bound to the built-in `model-gateway` role, which it writes out, until
  /// `expires` if given.
  func servingGateway(of current: VerifiedRoster, expires: Int64? = nil) throws -> VerifiedRoster {
    let key = gatewayKey.publicKey.rawRepresentation
    return try fleet.successor(of: current) { document in
      document.roles.append(
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
            Grant(permission: $0, scope: GrantScope(), condition: .none)
          }))
      document.identities.append(
        RosterIdentity(
          id: Self.gateway, kind: .node, owner: "operator",
          identityKey: RosterPublicKey(
            publicKey: key, protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
          presenceKey: nil, deviceClass: "mac", labels: [],
          bindings: [RoleBinding(role: "model-gateway", scope: nil, expires: expires)], status: .active,
          expires: nil, capacityCaps: Fleet.defaultCaps))
    }
  }

  /// `current` with the coordinator's entry changed by `change`.
  func changingCoordinator(
    of current: VerifiedRoster, _ change: (inout RosterIdentity) -> Void
  ) throws -> VerifiedRoster {
    try fleet.successor(of: current) { document in
      for index in document.identities.indices where document.identities[index].id == Self.coordinator {
        change(&document.identities[index])
      }
    }
  }
}

/// A coordinator in memory, as far as the client reaches it outside a session: the signed directory. It serves the
/// rosters and checkpoint the test publishes, and records every directory request.
final class DirectoryCoordinator: DirectoryCarrier {
  struct State {
    var rosters: [Data] = []
    var checkpoint: Data?
    /// Answers every directory request with this refusal, carrying the rosters a refused request would.
    var refusal: (status: Int, reason: String)?
    var unreachable = false
    var directoryRequests: [Data] = []
  }

  let state = Mutex(State())

  init(rosters: [VerifiedRoster], checkpoint: Data? = nil) {
    state.withLock {
      $0.rosters = rosters.map(\.encoded)
      $0.checkpoint = checkpoint
    }
  }

  func publish(_ roster: VerifiedRoster, checkpoint: Data?) {
    state.withLock {
      $0.rosters.append(roster.encoded)
      $0.checkpoint = checkpoint
    }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try state.withLock { state in
      guard !state.unreachable else { throw Unreachable() }
      state.directoryRequests.append(request)
      let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
      let delivered = DeliveredRosters(
        rosters: state.rosters.filter { version(of: $0) > after },
        rosterVersion: state.rosters.last.map(version) ?? 0, checkpoint: state.checkpoint)
      guard let refusal = state.refusal else { return .answer(delivered) }
      return .refused(CoordinatorProblem(status: refusal.status, reason: refusal.reason, rosters: delivered))
    }
  }

  var directoryRequests: [SignedObject] {
    state.withLock { $0.directoryRequests }.compactMap { try? SignedObject(parsing: $0) }
  }
}

struct Unreachable: Error {}

func version(of roster: Data) -> UInt64 {
  guard let object = try? SignedObject(parsing: roster) else { return 0 }
  return (try? StrictJSONBody.decode(RosterDocument.self, from: object.body))?.version ?? 0
}

/// `base`, `seconds` ahead.
struct AheadClock: VerifyingClock, SigningClock {
  let base: ManualClock
  let seconds: TimeInterval

  func now() -> Date { base.now().addingTimeInterval(seconds) }
}

/// A coordinator in memory with a session responder made from `CerebryteSession`, as the coordinator will serve
/// sessions: it answers the responder hint, the hello and each frame, opens the requests inside them and answers
/// each with ``answer(_:)``. The directory is ``DirectoryCoordinator``'s. For the model service it answers as the
/// gateway does, as a coordinator that routes its sessions will carry them.
final class SessionCoordinator: SessionCarrier {
  struct State {
    var hint = ClientFleet.coordinator
    /// The roster the responder checks hellos under.
    var roster: VerifiedRoster
    var pending: PendingSession?
    var session: ResponderSession?
    var hellos: [Data] = []
    /// Whether a session of the client's was open as each hello came.
    var openAtHello: [Bool] = []
    var hints = 0
    var requests: [SessionRequest] = []
    var closes = 0
    /// Forgets the session after each finish, as a coordinator restarting between frames would.
    var forgetsSessions = false
    /// Answers the next request with a frame whose tag is altered.
    var altersNextResponse = false
    /// Carries out the next request and answers it with no frame.
    var dropsNextResponse = false
    /// Carries out the next request, then throws, as a carrier that lost the answer does.
    var losesNextAnswer = false
    /// Carries out the next request, then forgets the session and answers `session_unknown`, as a relay that
    /// dropped the response and lied about the session could.
    var answersNextRequestUnknown = false
    /// Refuses the next request frame with this problem, without opening it.
    var refusesNextRequest: CoordinatorProblem?
    /// Answers the next request frame with a `close`, without carrying it out.
    var closesNextRequest = false
    /// Loses this many of the next `close` frames on the way, before they reach the responder, as a connection that
    /// fails does: each throws, and the session stays open.
    var closesLost = 0
    /// Takes this many of the next `close` frames, which end the session, then loses each answer: each throws.
    var closeAnswersLost = 0
    /// Refuses the next `close` frame with this problem, without opening it: the session stays open.
    var refusesNextClose: CoordinatorProblem?
    /// Opens a copy of the next request frame before the frame itself, as when someone on the path delivers one
    /// first: its request is carried out and its response sealed, to whoever sent the copy.
    var opensACopyOfNextRequestFirst = false
    /// Answers a request it has carried out before with this, such as ``SessionCoordinator/replayed``, as the
    /// coordinator answers an exact repeat of a signed request it recorded against replay and does not answer as the
    /// first.
    var answersRepeats: SessionResponse?
    /// Refuses the next hello with this reason, without checking it.
    var refusesNextHello: String?
    /// Fails every request frame with `RequestNotSent` once this many requests have been carried out, as a connection
    /// refused for the frame does.
    var refusesConnectionAfterRequests: Int?
    /// Throws on every hello, as a relay that blocks the handshake does.
    var blocksHellos = false
    /// How long each responder hint takes to come back, in seconds of the scene's clock.
    var responderTakes: TimeInterval = 0
    /// Forgets this many of the next hellos accepted before their finish arrives, as a restart between them does.
    var pendingToForget = 0
    /// What each accept states as the session's maximum age; nil for none, as a coordinator of an older release.
    var maximumAgeSeconds: Int64?
  }

  let state: Mutex<State>
  let directory: DirectoryCoordinator
  let identity: SessionIdentity
  let clock: ManualClock
  /// What the responder reads and signs by: the scene's clock, `clockAhead` seconds ahead.
  private let responderClock: AheadClock
  /// The client's monotonic clock, moved on by `acceptTakes` at each hello accepted.
  private let monotonic: ManualSleepClock
  private let acceptTakes: Duration
  private let service: ResponderService
  private let replayStore = InMemoryReplayStore()

  /// - Parameter service: the service the responder answers: as the coordinator, or as ``ClientFleet/gateway``.
  init(
    scene: ClientFleet, roster: VerifiedRoster? = nil, directory: DirectoryCoordinator,
    clockAhead: TimeInterval = 0, monotonic: ManualSleepClock = ManualSleepClock(),
    acceptTakes: Duration = .zero, service: ResponderService = .coordinator
  ) {
    state = Mutex(State(roster: roster ?? scene.roster))
    self.directory = directory
    self.service = service
    identity =
      switch service {
      case .coordinator: SessionIdentity(id: ClientFleet.coordinator, key: scene.coordinatorKey)
      case .model: SessionIdentity(id: ClientFleet.gateway, key: scene.gatewayKey)
      }
    clock = scene.clock
    responderClock = AheadClock(base: scene.clock, seconds: clockAhead)
    self.monotonic = monotonic
    self.acceptTakes = acceptTakes
  }

  /// The roster the responder checks hellos under, and the one the directory publishes.
  func adopt(_ roster: VerifiedRoster, checkpoint: Data?) {
    state.withLock { $0.roster = roster }
    directory.publish(roster, checkpoint: checkpoint)
  }

  /// A restart: every session ends.
  func restart() {
    state.withLock {
      $0.pending = nil
      $0.session = nil
    }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await directory.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> {
    state.withLock { state in
      state.hints += 1
      clock.advance(by: state.responderTakes)
      return .answer(ResponderHint(id: state.hint))
    }
  }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    try state.withLock { state in
      guard !state.blocksHellos else { throw Unreachable() }
      state.hellos.append(hello)
      state.openAtHello.append(state.session != nil)
      if let reason = state.refusesNextHello {
        state.refusesNextHello = nil
        return .refused(CoordinatorProblem(status: 401, reason: reason))
      }
      let responder = SessionResponder(
        identity: identity, service: service, roster: state.roster,
        highestEpochSeen: state.roster.document.epoch,
        clock: responderClock, signingClock: responderClock, replayStore: replayStore,
        maximumAgeSeconds: state.maximumAgeSeconds)
      switch Result(catching: { () throws(SessionRejection) in try responder.accept(hello) }) {
      case .success(let pending):
        state.pending = state.pendingToForget > 0 ? nil : pending
        state.pendingToForget = max(0, state.pendingToForget - 1)
        monotonic.advance(by: acceptTakes)
        return .answer(pending.accept)
      case .failure(let rejection):
        return .refused(CoordinatorProblem(status: 401, reason: rejection.reason))
      }
    }
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    try state.withLock { state in
      if let pending = state.pending {
        state.pending = nil
        switch Result(catching: { () throws(SessionRejection) in try pending.finish(frame) }) {
        case .success(let session):
          state.session = state.forgetsSessions ? nil : session
          return .answer(nil)
        case .failure(let rejection):
          return .refused(CoordinatorProblem(status: 401, reason: rejection.reason))
        }
      }
      // `u16 version || u8 type || ...`: type 4 is a close.
      if frame.count > 2, frame[frame.startIndex + 2] == 4 {
        if state.closesLost > 0 {
          state.closesLost -= 1
          throw Unreachable()
        }
        if let problem = state.refusesNextClose {
          state.refusesNextClose = nil
          return .refused(problem)
        }
      }
      guard let session = state.session else {
        return .refused(CoordinatorProblem(status: 401, reason: "session_unknown"))
      }
      if let carried = state.refusesConnectionAfterRequests, state.requests.count >= carried {
        throw RequestNotSent()
      }
      if state.opensACopyOfNextRequestFirst {
        state.opensACopyOfNextRequestFirst = false
        if case .request(let request) = try session.open(frame) {
          state.requests.append(request)
          _ = try session.seal(Self.answer(request))
        }
      }
      if let problem = state.refusesNextRequest {
        state.refusesNextRequest = nil
        state.session = nil
        return .refused(problem)
      }
      if state.closesNextRequest {
        state.closesNextRequest = false
        state.session = nil
        return .answer(session.close())
      }
      do {
        switch try session.open(frame) {
        case .closed:
          state.closes += 1
          state.session = nil
          if state.closeAnswersLost > 0 {
            state.closeAnswersLost -= 1
            throw Unreachable()
          }
          return .answer(nil)
        case .request(let request):
          let repeated = state.requests.contains(request) ? state.answersRepeats : nil
          state.requests.append(request)
          var sealed = try session.seal(repeated ?? Self.answer(request))
          if state.losesNextAnswer {
            state.losesNextAnswer = false
            throw Unreachable()
          }
          if state.answersNextRequestUnknown {
            state.answersNextRequestUnknown = false
            state.session = nil
            return .refused(CoordinatorProblem(status: 401, reason: "session_unknown"))
          }
          if state.dropsNextResponse {
            state.dropsNextResponse = false
            return .answer(nil)
          }
          if state.altersNextResponse {
            state.altersNextResponse = false
            sealed[sealed.count - 1] ^= 0x01
          }
          return .answer(sealed)
        }
      } catch let lost as Unreachable {
        throw lost
      } catch SessionFrameError.rejected(let rejection) where !rejection.followsOpening {
        // As the coordinator answers a frame refused before it opened: the session goes on.
        return .refused(CoordinatorProblem(status: 400, reason: rejection.answered))
      } catch {
        state.session = nil
        return .refused(CoordinatorProblem(status: 401, reason: "frame_rejected"))
      }
    }
  }

  var hellos: [SignedObject] { state.withLock { $0.hellos }.compactMap { try? SignedObject(parsing: $0) } }
  var requests: [SessionRequest] { state.withLock { $0.requests } }
  var closes: Int { state.withLock { $0.closes } }
  var openAtHello: [Bool] { state.withLock { $0.openAtHello } }
  var hints: Int { state.withLock { $0.hints } }

  /// The coordinator's refusal of a repeat it recorded against replay.
  static let replayed = SessionResponse(
    status: 409, contentType: "application/json; charset=utf-8", body: Data(#"{"reason":"replayed"}"#.utf8))

  /// The stub handler of every request: an empty page of jobs for `/jobs`, `not_found` for anything else.
  static func answer(_ request: SessionRequest) -> SessionResponse {
    let json = "application/json"
    guard request.method == "GET", request.path.hasPrefix("/jobs?") || request.path == "/jobs" else {
      return SessionResponse(status: 404, contentType: json, body: Data(#"{"reason":"not_found"}"#.utf8))
    }
    return SessionResponse(status: 200, contentType: json, body: Data(#"{"jobs":[]}"#.utf8))
  }
}

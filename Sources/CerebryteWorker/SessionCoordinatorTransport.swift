import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization

/// The worker's transport (docs/spec/worker.md, "Sessions"): its heartbeats, starts, results, prekeys and metrics
/// reports travel in its control session with the coordinator, one exchange at a time in the order they were made,
/// and its claims and enrollment outside it. The session opens as the engine's node, checked against the engine's
/// roster, which is caught up through the directory first when it is past its freshness bound.
///
/// Nothing is sent again here. A request that may have reached the coordinator with no authenticated response back
/// is ``CoordinatorAnswer/unreachable``: the session ends, and the next request opens a new one. One that never
/// left, the session not opening or the carrier never connecting, is ``CoordinatorAnswer/notSent``; so is one whose
/// handshake the coordinator refused, since a refused hello says nothing of the request. One that never left for the
/// worker's roster, past the bound after the directory answered, is ``CoordinatorAnswer/heldBack``: that is no
/// outage. The engine decides what to send again. Only a response inside the session is an answer, so only its times are measured by.
public final class SessionCoordinatorTransport: CoordinatorTransport, EnrollmentTransport {
  private let outside: any CoordinatorTransport & EnrollmentTransport
  private let carrier: any SessionCarrier
  /// Unused by the session, which names the coordinator itself; the generated client needs one.
  private let serverURL: URL
  private let logger: Logger
  private let outage = Outage()
  private let turn = ExchangeTurn()
  private let control = Mutex<ControlSession?>(nil)

  /// - Parameter claimWaitMaximumSeconds: the longest claim wait the worker asks for, which a claim outlasts.
  public convenience init(
    address: CoordinatorAddress, claimWaitMaximumSeconds: Int64,
    logger: Logger = Logger(label: "cerebryte-worker")
  ) {
    self.init(
      outside: HTTPCoordinatorTransport(
        address: address, claimWaitMaximumSeconds: claimWaitMaximumSeconds, logger: logger),
      carrier: APICarrier(address: address, logger: logger), serverURL: address.url, logger: logger)
  }

  /// - Parameters:
  ///   - outside: what carries the claims and the enrollment.
  ///   - carrier: what carries the responder hint, the handshake, each frame and the directory.
  init(
    outside: some CoordinatorTransport & EnrollmentTransport, carrier: any SessionCarrier, serverURL: URL,
    logger: Logger
  ) {
    self.outside = outside
    self.carrier = carrier
    self.serverURL = serverURL
    self.logger = logger
  }

  public func serve(_ engine: WorkerEngine) {
    let environment = engine.environment
    let metrics = environment.metrics
    // Why the last session ended, until the next opens.
    let ended = Mutex<ClientSessionEnd?>(nil)
    let roster = WorkerSessionRoster(engine: engine)
    let client = SessionClient(
      identity: SessionIdentity(id: environment.identity.nodeID, key: environment.identity.signingKey),
      roster: roster, carrier: carrier, clock: environment.clockGuard.clock,
      signingClock: environment.clockGuard.rawClock, logger: environment.logger, monotonic: environment.clock,
      resends: false,
      // A stalled checkpoint must not stall the fleet: the session opened under a fresh roster carries on, up to the
      // worker's own maximum age for it, and no other opens past the bound.
      staleRosterSessionMaximumAge: .seconds(environment.limits.staleRosterSessionMaximumAgeSeconds),
      onSessionOpened: { _ in
        metrics.increment(
          MetricCatalog.workerSessionsOpenedTotal,
          labels: [LabelValue(WorkerSessionLabel.control), LabelValue(SessionOpenResult.opened)])
        guard let reason = ended.withLock({ $0.take() }),
          let label = SessionEndLabel(rawValue: reason.rawValue)
        else { return }
        metrics.increment(MetricCatalog.workerSessionReopensTotal, labels: [LabelValue(label)])
      },
      onSessionEnded: { reason in ended.withLock { $0 = reason } })
    let api = Client(serverURL: serverURL, transport: SessionClientTransport(client: client))
    control.withLock { $0 = ControlSession(client: client, api: api, metrics: metrics, roster: roster) }
  }

  public func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    guard request.travelsInSession else { return await outside.send(request) }
    await turn.take()
    let answer = await exchange(request)
    await turn.pass()
    return answer
  }

  /// Takes the session's next turn, ahead of requests already waiting, and opens the session, if it is not open,
  /// before `make` signs the request: a heartbeat, which waits behind no more than the exchange in flight.
  public func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made) {
    await turn.take(ahead: true)
    let made: (CoordinatorRequest, Made)
    let unsent = await open()
    do {
      made = try await make()
    } catch {
      await turn.pass()
      throw error
    }
    let answer: CoordinatorAnswer
    if !made.0.travelsInSession {
      answer = await outside.send(made.0)
    } else if let unsent {
      answer = unsent
    } else {
      answer = await exchange(made.0)
    }
    await turn.pass()
    return (answer, made.1)
  }

  public func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await outside.send(call) }

  /// The requests waiting for the session's turn.
  var turnsWaiting: Int { get async { await turn.waiting } }

  // MARK: The control session

  /// Opens the control session if it is not open: nil once it is, or how a request it kept from leaving is answered.
  /// A failure to open is counted by its result, and logged as the request it held back.
  private func open() async -> CoordinatorAnswer? {
    guard let control = control.withLock({ $0 }) else { return .notSent }
    do {
      _ = try await control.client.openedSession()
      return nil
    } catch {
      control.metrics.increment(
        MetricCatalog.workerSessionsOpenedTotal,
        labels: [LabelValue(WorkerSessionLabel.control), LabelValue(SessionOpenResult(error))])
      failed(error)
      return await unsent(error, in: control)
    }
  }

  /// Carries `request` in the control session, opened first when it is not.
  private func exchange(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    if let unsent = await open() { return unsent }
    guard let control = control.withLock({ $0 }) else { return .notSent }
    do {
      let answer = try await HTTPCoordinatorTransport.answer(request, from: control.api)
      outage.end()
      return answer
    } catch {
      failed(error)
      return Self.neverLeft(error) ? await unsent(error, in: control) : .unreachable
    }
  }

  /// A request that never left for `error`: held back for a roster past the bound, which the session client reports
  /// once the directory answered with none fresher; otherwise not sent. A worker that holds no roster is never held
  /// back, since no `roster_stale` would say why it went quiet.
  private func unsent(_ error: any Error, in control: ControlSession) async -> CoordinatorAnswer {
    guard Self.isRosterStale(error), await control.roster.heldRoster() != nil else { return .notSent }
    return .heldBack
  }

  private static func isRosterStale(_ error: any Error) -> Bool {
    if let wrapped = error as? ClientError { return isRosterStale(wrapped.underlyingError) }
    return error as? ClientFailure == .rosterStale
  }

  /// One warning per outage says why it began; the rest would only repeat it every back-off.
  private func failed(_ error: any Error) {
    logger.log(
      level: outage.begin() ? .warning : .debug, "coordinator_request_failed",
      metadata: ["error": "\(Self.described(error))"])
  }

  /// Whether the failure behind `error` came before any request frame left: a session failure that is not an
  /// outcome unknown. Anything else, such as a response that does not decode, followed a request that may have run.
  static func neverLeft(_ error: any Error) -> Bool {
    if let wrapped = error as? ClientError { return neverLeft(wrapped.underlyingError) }
    guard let failure = error as? ClientFailure else { return false }
    if case .outcomeUnknown = failure { return false }
    return true
  }

  /// A session failure by its stable reason; anything else by its type, since its description can carry what the
  /// coordinator sent.
  private static func described(_ error: any Error) -> String {
    if let wrapped = error as? ClientError { return described(wrapped.underlyingError) }
    return (error as? ClientFailure)?.reason ?? "\(type(of: error))"
  }
}

extension CoordinatorRequest {
  /// Every request but the claim, which waits for work for up to its wait and would hold the session that long.
  var travelsInSession: Bool {
    if case .claim = self { return false }
    return true
  }
}

/// The control session's client, the generated client carried inside it, and the metrics its opening is counted in.
private struct ControlSession: Sendable {
  let client: SessionClient
  let api: Client
  let metrics: MetricRegistry
  /// The engine's roster, which the session is checked against.
  let roster: WorkerSessionRoster
}

/// The control session's turn: one exchange at a time, in the order they were asked for but those taken `ahead`, which
/// go first, so a request made inside its turn leaves at once.
private actor ExchangeTurn {
  private var isBusy = false
  private var ahead: [CheckedContinuation<Void, Never>] = []
  private var queue: [CheckedContinuation<Void, Never>] = []

  var waiting: Int { ahead.count + queue.count }

  func take(ahead isAhead: Bool = false) async {
    guard isBusy else {
      isBusy = true
      return
    }
    await withCheckedContinuation { isAhead ? ahead.append($0) : queue.append($0) }
  }

  /// Hands the turn to the oldest waiting ahead, else the oldest waiting, or frees it.
  func pass() {
    if !ahead.isEmpty {
      ahead.removeFirst().resume()
    } else if !queue.isEmpty {
      queue.removeFirst().resume()
    } else {
      isBusy = false
    }
  }
}

extension SessionOpenResult {
  init(_ failure: ClientFailure) {
    switch failure {
    case .refused: self = .refused
    case .unreachable: self = .unreachable
    case .rosterStale: self = .rosterStale
    case .responderNotRouting: self = .responderNotRouting
    case .handshake: self = .acceptRefused
    case .frame, .closed, .outcomeUnknown, .storeUnavailable, .signingFailed: self = .failed
    }
  }
}

/// The worker's roster as its session checks the coordinator against it (docs/spec/session.md, "The initiator's
/// roster"): the engine's own, held to the bound the worker claims by, and caught up through the signed directory,
/// each roster and checkpoint adopted as from a heartbeat's reply and counted under source `directory`.
final class WorkerSessionRoster: SessionRoster {
  private weak let engine: WorkerEngine?
  /// The roster the engine last answered with: what ``isFresh(at:)`` judges, which the session asks only just after.
  private let answered = Mutex<HeldRoster?>(nil)

  init(engine: WorkerEngine) { self.engine = engine }

  func isFresh(at now: Int64) -> Bool {
    answered.withLock { $0 }?.staleness.permits(.other, at: now) ?? false
  }

  func heldRoster() async -> HeldRoster? { await engine?.heldRoster }

  func fresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    guard let engine else { throw .closed }
    return remember(try await engine.freshRoster(through: carrier))
  }

  @discardableResult
  func refresh(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    guard let engine else { throw .closed }
    return remember(try await engine.catchUp(through: carrier))
  }

  private func remember(_ held: HeldRoster) -> HeldRoster {
    answered.withLock { $0 = held }
    return held
  }
}

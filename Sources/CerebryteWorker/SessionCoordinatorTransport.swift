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

/// The worker's transport (docs/spec/worker.md, "Sessions"): two sessions with the coordinator, each opened as the
/// engine's node and checked against the engine's roster, which is caught up through the directory first when it is
/// past its freshness bound. Its heartbeats, starts, results, prekeys and metrics reports travel in its control
/// session, one exchange at a time in the order they were made; its claims in a claim session of their own, so a claim
/// waiting for work never holds them back. Its enrollment travels outside both.
///
/// Nothing is sent again here. A request that may have reached the coordinator with no authenticated response back
/// is ``CoordinatorAnswer/unreachable``: its session ends, and its next request opens a new one. One that never
/// left, the session not opening or the carrier never connecting, is ``CoordinatorAnswer/notSent``; so is one whose
/// handshake the coordinator refused, since a refused hello says nothing of the request. One that never left for the
/// worker's roster, past the bound after the directory answered, is ``CoordinatorAnswer/heldBack``: that is no
/// outage. The engine decides what to send again. Only a response inside a session is an answer, so only its times
/// are measured by.
public final class SessionCoordinatorTransport: CoordinatorTransport, EnrollmentTransport {
  private let enrollment: any EnrollmentTransport
  private let controlCarrier: any SessionCarrier
  private let claimCarrier: any SessionCarrier
  /// Unused by the sessions, which name the coordinator themselves; the generated client needs one.
  private let serverURL: URL
  private let logger: Logger
  private let turn = ExchangeTurn()
  private let sessions = Mutex<(control: WorkerSession, claim: WorkerSession)?>(nil)

  /// - Parameter claimWaitMaximumSeconds: the longest claim wait the worker asks for, which a claim outlasts.
  public convenience init(
    address: CoordinatorAddress, claimWaitMaximumSeconds: Int64,
    logger: Logger = Logger(label: "cerebryte-worker")
  ) {
    self.init(
      control: APICarrier(address: address, logger: logger),
      claim: APICarrier(address: address, claimWaitMaximumSeconds: claimWaitMaximumSeconds, logger: logger),
      serverURL: address.url, logger: logger)
  }

  /// - Parameters:
  ///   - control: what carries the control session, with its directory reads, and the enrollment.
  ///   - claim: what carries the claim session, with its directory reads: one whose requests outlast a claim's wait.
  init(
    control: any SessionCarrier & EnrollmentTransport, claim: any SessionCarrier, serverURL: URL,
    logger: Logger
  ) {
    enrollment = control
    controlCarrier = control
    claimCarrier = claim
    self.serverURL = serverURL
    self.logger = logger
  }

  public func serve(_ engine: WorkerEngine) {
    let limits = engine.environment.limits
    let control = session(
      .control, for: engine, through: controlCarrier,
      // A stalled checkpoint must not stall the fleet: the session opened under a fresh roster carries on, up to the
      // worker's own maximum age for it, and no other opens past the bound.
      staleRosterSessionMaximumAge: .seconds(limits.staleRosterSessionMaximumAgeSeconds))
    // The worker claims nothing past the bound, so its claim session is never kept past it.
    let claim = session(.claim, for: engine, through: claimCarrier, staleRosterSessionMaximumAge: nil)
    sessions.withLock { $0 = (control, claim) }
  }

  /// The session `label` names, opened as the engine's node through `carrier`, each opening counted, and each of its
  /// lines logged, under `label`.
  private func session(
    _ label: WorkerSessionLabel, for engine: WorkerEngine, through carrier: any SessionCarrier,
    staleRosterSessionMaximumAge: Duration?
  ) -> WorkerSession {
    let environment = engine.environment
    let metrics = environment.metrics
    var logger = environment.logger
    logger[metadataKey: "session"] = "\(label.rawValue)"
    // Why the session's last one ended, until the next opens.
    let ended = Mutex<ClientSessionEnd?>(nil)
    let roster = WorkerSessionRoster(engine: engine)
    let client = SessionClient(
      identity: SessionIdentity(id: environment.identity.nodeID, key: environment.identity.signingKey),
      roster: roster, carrier: carrier, clock: environment.clockGuard.clock,
      signingClock: environment.clockGuard.rawClock, logger: logger, monotonic: environment.clock,
      resends: false, staleRosterSessionMaximumAge: staleRosterSessionMaximumAge,
      reopenMargin: .seconds(environment.limits.sessionReopenMarginSeconds),
      // A claim waits for work for up to its longest wait, so the claim session reopens early enough that one fits.
      reopenLead: label == .claim ? .seconds(environment.limits.claimWaitMaximumSeconds) : .zero,
      closeRetries: environment.limits.sessionCloseRetries,
      onSessionOpened: { _ in
        metrics.increment(
          MetricCatalog.workerSessionsOpenedTotal,
          labels: [LabelValue(label), LabelValue(SessionOpenResult.opened)])
        guard let reason = ended.withLock({ $0.take() }),
          let reopened = SessionEndLabel(rawValue: reason.rawValue)
        else { return }
        metrics.increment(
          MetricCatalog.workerSessionReopensTotal, labels: [LabelValue(label), LabelValue(reopened)])
      },
      onSessionEnded: { reason in ended.withLock { $0 = reason } })
    let api = Client(serverURL: serverURL, transport: SessionClientTransport(client: client))
    return WorkerSession(
      label: label, client: client, api: api, metrics: metrics, roster: roster, outage: Outage())
  }

  /// A claim in the claim session, which waits for no other request and holds none back; any other request in the
  /// control session, in its turn.
  public func send(_ request: CoordinatorRequest) async -> CoordinatorAnswer {
    guard let sessions = sessions.withLock({ $0 }) else { return .notSent }
    guard !request.isClaim else { return await exchange(request, in: sessions.claim) }
    await turn.take()
    let answer = await exchange(request, in: sessions.control)
    await turn.pass()
    return answer
  }

  /// Takes the control session's next turn, ahead of requests already waiting, and opens the session, if it is not
  /// open, before `make` signs the request: a heartbeat, which waits behind no more than the exchange in flight. A
  /// claim made so leaves the turn first, for the claim session.
  public func send<Made: Sendable>(
    making make: @Sendable () async throws -> (CoordinatorRequest, Made)
  ) async throws -> (CoordinatorAnswer, Made) {
    guard let sessions = sessions.withLock({ $0 }) else { return (.notSent, try await make().1) }
    await turn.take(ahead: true)
    let made: (CoordinatorRequest, Made)
    let unsent = await open(sessions.control)
    do {
      made = try await make()
    } catch {
      await turn.pass()
      throw error
    }
    if made.0.isClaim {
      await turn.pass()
      return (await exchange(made.0, in: sessions.claim), made.1)
    }
    let answer: CoordinatorAnswer
    if let unsent {
      answer = unsent
    } else {
      answer = await exchange(made.0, in: sessions.control)
    }
    await turn.pass()
    return (answer, made.1)
  }

  public func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { await enrollment.send(call) }

  /// Closes the claim session and opens a new one once less than its margin is left of the maximum age the
  /// coordinator stated, unless a claim waits in it: that claim is never cut, and the next claim checks before it
  /// is sent. A failure to open the next is counted and logged as one before a request is.
  public func renewClaimSession() async {
    guard let claim = sessions.withLock({ $0?.claim }) else { return }
    do {
      try await claim.client.renewIfExpiring()
    } catch {
      openingFailed(error, in: claim)
    }
  }

  /// The requests waiting for the control session's turn.
  var turnsWaiting: Int { get async { await turn.waiting } }

  // MARK: The sessions

  /// Opens `session` if it is not open: nil once it is, or how a request it kept from leaving is answered. A failure
  /// to open is counted by its session and result, and logged as the request it held back.
  private func open(_ session: WorkerSession) async -> CoordinatorAnswer? {
    do {
      _ = try await session.client.openedSession()
      return nil
    } catch {
      openingFailed(error, in: session)
      return await unsent(error, in: session)
    }
  }

  private func openingFailed(_ error: ClientFailure, in session: WorkerSession) {
    session.metrics.increment(
      MetricCatalog.workerSessionsOpenedTotal,
      labels: [LabelValue(session.label), LabelValue(SessionOpenResult(error))])
    failed(error, in: session)
  }

  /// Carries `request` in `session`, opened first when it is not.
  private func exchange(_ request: CoordinatorRequest, in session: WorkerSession) async -> CoordinatorAnswer {
    if let unsent = await open(session) { return unsent }
    do {
      let answer = try await CoordinatorRequests.answer(request, from: session.api)
      session.outage.end()
      return answer
    } catch {
      failed(error, in: session)
      return Self.neverLeft(error) ? await unsent(error, in: session) : .unreachable
    }
  }

  /// A request that never left for `error`: held back for a roster past the bound, which the session client reports
  /// once the directory answered with none fresher; otherwise not sent. A worker that holds no roster is never held
  /// back, since no `roster_stale` would say why it went quiet.
  private func unsent(_ error: any Error, in session: WorkerSession) async -> CoordinatorAnswer {
    guard Self.isRosterStale(error), await session.roster.heldRoster() != nil else { return .notSent }
    return .heldBack
  }

  private static func isRosterStale(_ error: any Error) -> Bool {
    if let wrapped = error as? ClientError { return isRosterStale(wrapped.underlyingError) }
    return error as? ClientFailure == .rosterStale
  }

  /// One warning per outage of `session` says why it began; the rest would only repeat it every back-off. An answer in
  /// the other session does not end it.
  private func failed(_ error: any Error, in session: WorkerSession) {
    logger.log(
      level: session.outage.begin() ? .warning : .debug, "coordinator_request_failed",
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
  /// The claim, which waits for work for up to its wait, and so travels in a session of its own.
  var isClaim: Bool {
    if case .claim = self { return true }
    return false
  }
}

/// One of the worker's sessions: the session's client, the generated client carried inside it, the metrics its
/// opening is counted in under its label, the engine's roster, which it is checked against, and whether its last
/// request went unanswered.
private struct WorkerSession: Sendable {
  let label: WorkerSessionLabel
  let client: SessionClient
  let api: Client
  let metrics: MetricRegistry
  let roster: WorkerSessionRoster
  let outage: Outage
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
    // A worker's sessions are with the coordinator alone, so it never names a serving responder.
    case .responderNotServing, .frame, .closed, .outcomeUnknown, .storeUnavailable, .signingFailed:
      self = .failed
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

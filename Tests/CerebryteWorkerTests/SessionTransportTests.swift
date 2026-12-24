import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteSessionClient
@testable import CerebryteWorker

// The worker's session transport (docs/spec/worker.md, "Sessions"), as far as it can be shown without a coordinator:
// end to end, with one, in EndToEndTests.

/// A heartbeat is signed when its turn to be sent comes, not before it waits for one: what it reports as its sent
/// time is when its exchange began, so time spent behind another request never widens a clock sample.
@Test(.timeLimit(.minutes(1))) func aHeartbeatIsSignedWhenItsTurnComes() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  setup.transport.holdTurn()
  let round = Task { try await engine.heartbeat() }
  try await eventually { setup.transport.turnsWaiting == 1 }
  setup.fleet.clock.advance(by: 30)
  setup.transport.passTurn()
  let heartbeat = try await setup.transport.nextHeartbeat()
  #expect(try heartbeat.object.header.issuedAt == setup.fleet.clock.unixSeconds)
  let body = try StrictJSONBody.decode(HeartbeatBody.self, from: try heartbeat.object.body)
  #expect(body.clock.sentAtMilliseconds == wholeMilliseconds(setup.fleet.clock.now()))
  heartbeat.answer(.heartbeat(try setup.reply()))
  try await value(of: round)
}

/// A heartbeat waiting for the session's turn takes the next one, ahead of requests that asked before it, so it waits
/// behind no more than the exchange in flight; it is still signed only once that turn comes.
@Test(.timeLimit(.minutes(1))) func aWaitingHeartbeatTakesTheNextTurn() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let carrier = StallingCarrier()
  defer { carrier.releaseAll() }
  let transport = try sessionTransport(control: carrier, logger: setup.log.logger)
  transport.serve(engine)
  let reference = AttemptReference(jobID: "job", attempt: 1)
  // Each request's turn opens the session first, which stalls at the carrier until let go.
  let inFlight = Task { await transport.send(.result(Data(), reference)) }
  try await eventually { carrier.stalled == 1 }
  let queued = Task { await transport.send(.reportMetrics(Data())) }
  try await eventually { await transport.turnsWaiting == 1 }
  let signed = Mutex(0)
  let heartbeat = Task {
    try await transport.send(making: {
      signed.withLock { $0 += 1 }
      return (CoordinatorRequest.heartbeat(Data()), ())
    })
  }
  try await eventually { await transport.turnsWaiting == 2 }
  carrier.release()
  try await eventually { carrier.stalled == 1 && carrier.calls == 2 }
  #expect(signed.withLock { $0 } == 0)
  carrier.release()
  try await eventually { carrier.stalled == 1 && carrier.calls == 3 }
  #expect(signed.withLock { $0 } == 1)
  carrier.release()
  #expect(await inFlight.value == .notSent)
  #expect(try await heartbeat.value.0 == .notSent)
  #expect(await queued.value == .notSent)
}

/// Past the bound, the worker asks the directory for a fresh roster once a heartbeat interval at most, however many
/// requests ask for one, since each read is charged to its request budget; and at once when the roster goes past the
/// bound again after it was fresh.
@Test(.timeLimit(.minutes(1))) func aStaleRosterAsksTheDirectoryOnceAHeartbeatInterval() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let directory = CountingDirectory(DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil))
  let stale = { () async throws -> Void in
    await #expect(throws: ClientFailure.rosterStale) { try await engine.freshRoster(through: directory) }
  }
  setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  for _ in 0..<3 { try await stale() }
  #expect(directory.calls == 1)
  setup.clock.advance(by: .seconds(JobObjects.heartbeatInterval - 1))
  try await stale()
  #expect(directory.calls == 1)
  setup.clock.advance(by: .seconds(1))
  try await stale()
  #expect(directory.calls == 2)
  directory.answer(try setup.chain())
  setup.clock.advance(by: .seconds(JobObjects.heartbeatInterval))
  #expect(try await engine.freshRoster(through: directory).head.rosterVersion == 1)
  #expect(directory.calls == 3)
  setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  try await stale()
  #expect(directory.calls == 4)
}

/// With the roster past the bound, a request is held back only when the directory answered with no roster fresher: one
/// whose directory read got no answer is not sent, an outage, and so is every request within the heartbeat interval
/// after it, which the directory is not asked again for. Heartbeats and other requests alike.
@Test(.timeLimit(.minutes(1))) func aStaleRosterHoldsARequestBackOnlyWhenTheDirectoryAnswered() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let carrier = DirectoryOnlyCarrier(DeliveredRosters(rosters: [], rosterVersion: 1, checkpoint: nil))
  let transport = try sessionTransport(control: carrier, logger: setup.log.logger)
  transport.serve(engine)
  let answers = { () async throws -> [CoordinatorAnswer] in
    let heartbeat = try await transport.send(making: { (CoordinatorRequest.heartbeat(Data()), ()) }).0
    return [heartbeat, await transport.send(.reportMetrics(Data()))]
  }
  setup.fleet.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  #expect(try await answers() == [.heldBack, .heldBack])
  carrier.goUnreachable()
  setup.clock.advance(by: .seconds(JobObjects.heartbeatInterval))
  #expect(try await answers() == [.notSent, .notSent])
  #expect(carrier.directoryReads == 2)
}

/// A worker that holds no roster is never held back: a directory that answers its first read with nothing leaves its
/// requests not sent, and its heartbeats unanswered raise the outage.
@Test(.timeLimit(.minutes(1))) func aWorkerWithNoRosterIsNotHeldBack() async throws {
  let setup = try EngineSetup()
  let carrier = DirectoryOnlyCarrier(DeliveredRosters(rosters: [], rosterVersion: 0, checkpoint: nil))
  let transport = try sessionTransport(control: carrier, logger: setup.log.logger)
  let engine = try setup.engine(transport: transport)
  #expect(await transport.send(.reportMetrics(Data())) == .notSent)
  #expect(try await transport.send(making: { (CoordinatorRequest.heartbeat(Data()), ()) }).0 == .notSent)
  let threshold = WorkerAlertThresholds.standard.coordinatorUnreachableAfterSeconds
  let round = Task { try await engine.heartbeat() }
  try await eventually { setup.clock.sleeperCount == 1 }
  setup.clock.advance(by: .seconds(threshold + 1))
  await engine.watch()
  #expect(setup.alerts.all == [.coordinatorUnreachable(unansweredSeconds: threshold + 1)])
  round.cancel()
  await #expect(throws: CancellationError.self) { try await value(of: round) }
}

/// Only a failure before any request frame left is "not sent": a session that did not open, for any reason, or a
/// frame that never left. Once a frame may have left, any failure is "no answer", whatever the generated client
/// wraps it in, and whatever went wrong after: a response that did not decode followed a request that may have run.
@Test(.timeLimit(.minutes(1))) func aSessionFailureIsNotSentOnlyBeforeAFrameLeft() {
  let refusal = CoordinatorProblem(status: 401, reason: "session_unknown")
  let neverLeft: [ClientFailure] = [
    .unreachable, .refused(refusal), .rosterStale, .responderNotRouting("coordinator-1"), .closed,
    .storeUnavailable, .signingFailed,
  ]
  for failure in neverLeft {
    #expect(SessionCoordinatorTransport.neverLeft(failure), "\(failure)")
    #expect(SessionCoordinatorTransport.neverLeft(wrapped(failure)), "\(failure)")
  }
  let mayHaveLeft: [any Error] = [
    ClientFailure.outcomeUnknown(.unreachable), ClientFailure.outcomeUnknown(.refused(refusal)),
    wrapped(ClientFailure.outcomeUnknown(.refused(refusal))), wrapped(UndecodableResponse()),
  ]
  for error in mayHaveLeft { #expect(!SessionCoordinatorTransport.neverLeft(error), "\(error)") }
}

/// A claim travels in the claim session, and every other request in the control session: a claim waiting there holds
/// no other request back, and takes no turn of the control session's.
@Test(.timeLimit(.minutes(1))) func aClaimTravelsInItsOwnSessionAndHoldsNoTurn() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let (control, claim) = (StallingCarrier(), StallingCarrier())
  defer {
    control.releaseAll()
    claim.releaseAll()
  }
  let transport = try sessionTransport(control: control, claim: claim, logger: setup.log.logger)
  transport.serve(engine)
  let claimed = Task { await transport.send(.claim(Data())) }
  try await eventually { claim.stalled == 1 }
  let reference = AttemptReference(jobID: "job", attempt: 1)
  let others: [CoordinatorRequest] = [
    .heartbeat(Data()), .start(Data(), reference), .result(Data(), reference), .publishPrekey(Data()),
    .reportMetrics(Data()),
  ]
  for (index, request) in others.enumerated() {
    let sent = Task { await transport.send(request) }
    try await eventually { control.stalled == 1 && control.calls == index + 1 }
    #expect(await transport.turnsWaiting == 0)
    control.release()
    #expect(await sent.value == .notSent, "\(request)")
  }
  #expect(claim.calls == 1)
  claim.release()
  #expect(await claimed.value == .notSent)
  #expect(control.calls == others.count)
}

/// A claim made in the control session's turn, as a heartbeat is, leaves the turn before it is sent, in the claim
/// session: a request waiting for the turn goes while the claim waits.
@Test(.timeLimit(.minutes(1))) func aClaimMadeInATurnLeavesTheTurnForItsOwnSession() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let claim = StallingCarrier()
  defer { claim.releaseAll() }
  let transport = try sessionTransport(
    control: DirectoryOnlyCarrier(DeliveredRosters(rosters: [], rosterVersion: 0, checkpoint: nil)),
    claim: claim,
    logger: setup.log.logger)
  transport.serve(engine)
  let claimed = Task { try await transport.send(making: { (CoordinatorRequest.claim(Data()), ()) }) }
  try await eventually { claim.stalled == 1 }
  let reported = Mutex<CoordinatorAnswer?>(nil)
  let report = Task {
    let answer = await transport.send(.reportMetrics(Data()))
    reported.withLock { $0 = answer }
  }
  try await eventually { reported.withLock { $0 } != nil }
  #expect(reported.withLock { $0 } == .notSent)
  await report.value
  claim.release()
  #expect(try await claimed.value.0 == .notSent)
}

/// Each session's openings and reopenings are counted under its own label, from a set the catalog bounds.
@Test(.timeLimit(.minutes(1))) func theSessionsAreTheControlAndTheClaimSessions() {
  #expect(WorkerSessionLabel.allCases.map(\.rawValue) == ["control", "claim"])
}

/// Every way a session ends is a reopen reason the worker can count, and every reason counted is one: the label is
/// the session's end by its raw value, so the two lists must not drift apart.
@Test(.timeLimit(.minutes(1))) func everySessionEndIsAReopenReason() {
  #expect(Set(ClientSessionEnd.allCases.map(\.rawValue)) == Set(SessionEndLabel.allCases.map(\.rawValue)))
}

private struct UndecodableResponse: Error {}

/// The worker's transport over `control`, and `claim` for its claim session: by default one never reached.
private func sessionTransport(
  control: any SessionCarrier, claim: any SessionCarrier = UnreachableCarrier(), logger: Logger
) throws -> SessionCoordinatorTransport {
  SessionCoordinatorTransport(
    control: EnrollingCarrier(control), claim: claim,
    serverURL: try CoordinatorAddress("http://127.0.0.1:9").url,
    logger: logger)
}

/// `carrier`, which no test enrolls through.
private struct EnrollingCarrier: SessionCarrier, EnrollmentTransport {
  let carrier: any SessionCarrier

  init(_ carrier: any SessionCarrier) { self.carrier = carrier }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await carrier.directory(request)
  }
  func responder() async throws -> CarrierAnswer<ResponderHint> { try await carrier.responder() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await carrier.open(hello) }
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { try await carrier.exchange(frame) }
  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { .unreachable }
}

/// A carrier whose every connection is refused.
private struct UnreachableCarrier: SessionCarrier {
  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> { throw RequestNotSent() }
  func responder() async throws -> CarrierAnswer<ResponderHint> { throw RequestNotSent() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { throw RequestNotSent() }
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { throw RequestNotSent() }
}

/// `error` as the generated client throws it.
private func wrapped(_ error: any Error) -> ClientError {
  ClientError(
    operationID: "reportHeartbeat", operationInput: (), causeDescription: "", underlyingError: error)
}

/// A carrier on which every session opens stalls at the responder hint until the test lets it go, then fails as a
/// connection never made.
private final class StallingCarrier: SessionCarrier {
  private struct State {
    var calls = 0
    var stalled: [CheckedContinuation<Void, Never>] = []
  }

  private let state = Mutex(State())

  /// The responder hints asked for, and those still stalled.
  var calls: Int { state.withLock { $0.calls } }
  var stalled: Int { state.withLock { $0.stalled.count } }

  /// Lets the oldest stalled call go.
  func release() {
    state.withLock { $0.stalled.isEmpty ? nil : $0.stalled.removeFirst() }?.resume()
  }

  func releaseAll() {
    for call in state.withLock({ state in
      defer { state.stalled = [] }; return state.stalled
    }) { call.resume() }
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> {
    await withCheckedContinuation { call in
      state.withLock {
        $0.calls += 1
        $0.stalled.append(call)
      }
    }
    throw RequestNotSent()
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> { throw RequestNotSent() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { throw RequestNotSent() }
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { throw RequestNotSent() }
}

/// A coordinator that answers only its directory, with the rosters it is given until it goes unreachable; it is never
/// asked for more while the worker's roster stays past the bound.
private final class DirectoryOnlyCarrier: SessionCarrier {
  private let state: Mutex<(answer: DeliveredRosters?, reads: Int)>

  init(_ answer: DeliveredRosters) { state = Mutex((answer, 0)) }

  var directoryReads: Int { state.withLock { $0.reads } }

  func goUnreachable() { state.withLock { $0.answer = nil } }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    let answer = state.withLock { state in
      state.reads += 1
      return state.answer
    }
    guard let answer else { throw RequestNotSent() }
    return .answer(answer)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { throw RequestNotSent() }
  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { throw RequestNotSent() }
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { throw RequestNotSent() }
}

/// A directory that answers every read with the rosters it is given, and counts the reads.
private final class CountingDirectory: DirectoryCarrier {
  private let state: Mutex<(answer: DeliveredRosters, calls: Int)>

  init(_ answer: DeliveredRosters) { state = Mutex((answer, 0)) }

  var calls: Int { state.withLock { $0.calls } }

  func answer(_ rosters: DeliveredRosters) { state.withLock { $0.answer = rosters } }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    .answer(
      state.withLock {
        $0.calls += 1
        return $0.answer
      })
  }
}

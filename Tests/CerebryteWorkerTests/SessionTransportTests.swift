import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import OpenAPIRuntime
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

/// Every request travels in the session but the claim, which waits for work and would hold the session as long.
@Test(.timeLimit(.minutes(1))) func everyRequestButTheClaimTravelsInTheSession() {
  let reference = AttemptReference(jobID: "job", attempt: 1)
  let inSession: [CoordinatorRequest] = [
    .heartbeat(Data()), .start(Data(), reference), .result(Data(), reference), .publishPrekey(Data()),
    .reportMetrics(Data()),
  ]
  for request in inSession { #expect(request.travelsInSession, "\(request)") }
  #expect(!CoordinatorRequest.claim(Data()).travelsInSession)
}

private struct UndecodableResponse: Error {}

/// `error` as the generated client throws it.
private func wrapped(_ error: any Error) -> ClientError {
  ClientError(
    operationID: "reportHeartbeat", operationInput: (), causeDescription: "", underlyingError: error)
}

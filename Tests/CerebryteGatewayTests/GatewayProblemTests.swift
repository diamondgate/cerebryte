import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteStorage
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteGateway

// The gateway's refusals are the coordinator's: the same status, reason, wait and session response for each.

/// Every refusal of a session table, a handshake's for each of its reasons and a frame's for each of its.
private let refusals: [SessionRefusal] =
  [
    .rosterUnavailable, .capacity, .unknown, .verificationBusy, .relayNotAllowed,
    .rateLimited(retryAfterSeconds: 7),
  ]
  + SignedObjectRejection.allCases.map { .handshake(.object($0)) }
  + StrictJSONBodyError.allCases.map { .handshake(.body($0)) }
  + FrameRejection.allCases.map { .handshake(.frame($0)) }
  + FrameRejection.allCases.map { .frame($0) }
  + [
    SessionRejection.signersNotAuthorized, .responderMismatch, .responderNotRouting, .responderNotServing,
    .initiatorMismatch, .suiteMismatch, .transcriptMismatch, .invalidPublicKey, .invalidEncapsulation,
    .pendingEnded, .keyGenerationFailed, .signingFailed, .sealingFailed,
  ].map { .handshake(listed($0)) }

/// `rejection`, once an exhaustive switch has named its case: a case added to ``SessionRejection`` does not compile
/// here until it is named, and so listed above.
private func listed(_ rejection: SessionRejection) -> SessionRejection {
  switch rejection {
  case .object, .body, .frame, .signersNotAuthorized, .responderMismatch, .responderNotRouting,
    .responderNotServing, .initiatorMismatch, .suiteMismatch, .transcriptMismatch, .invalidPublicKey,
    .invalidEncapsulation, .pendingEnded, .keyGenerationFailed, .signingFailed, .sealingFailed:
    rejection
  }
}

/// Each of the gateway's own refusals beside the coordinator's that answers the same.
private let answers: [(GatewayProblem, APIProblem)] =
  refusals.map { (.session($0), APIProblem($0)) }
  + [
    (.sessionUnavailable, .sessionUnavailable), (.rosterStale, .queue(.object(.rosterStale))),
    (.notFound, .queue(.notFound)), (.bodyTooLarge, .bodyTooLarge), (.responseTooLarge, .responseTooLarge),
    (.internalError, .unrepresentable),
  ]
  + ClockState.allCases.compactMap(\.refusalReason).map {
    (.clockRefused(reason: $0), .clockRefused(reason: $0))
  }
  + AuthorizationDenial.allCases.map { (.denied($0), .queue(.permissionDenied($0))) }

@Test(.timeLimit(.minutes(1))) func everyRefusalIsAnsweredAsTheCoordinatorAnswersIt() {
  for (gateway, coordinator) in answers {
    #expect(gateway.status == coordinator.status, "\(gateway)")
    #expect(gateway.reason == coordinator.reason, "\(gateway)")
    #expect(gateway.retryAfterSeconds == coordinator.response.headers.Retry_hyphen_After, "\(gateway)")
    #expect(gateway.sessionResponse == SessionDispatcher.problem(coordinator), "\(gateway)")
  }
  #expect(answers.count > 80)
}

/// The listing's refusal for no `model.invoke` binding at all is the control API's for a grant not held.
@Test(.timeLimit(.minutes(1))) func aGrantNotHeldIsRefusedAsTheControlAPIRefusesIt() {
  #expect(GatewayProblem.denied(.permissionNotGranted).status == 403)
  #expect(GatewayProblem.denied(.permissionNotGranted).reason == "permission_not_granted")
}

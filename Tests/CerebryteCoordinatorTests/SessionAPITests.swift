import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import CerebryteCoordinator

let sessionFrameMediaType = "application/vnd.cerebryte.session-frame"

/// Until the coordinator holds an identity to answer as, every session operation is unavailable, and says when to
/// ask again.
@Test(.timeLimit(.minutes(1)))
func sessionOperationsAreUnavailableBeforeTheCoordinatorEnrolls() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    let responses = [
      try await client.execute(uri: "/sessions/responder", method: .get),
      try await client.post("/sessions", Data("hello".utf8)),
      try await client.post("/sessions/frames", Data("frame".utf8), mediaType: sessionFrameMediaType),
    ]
    for response in responses {
      #expect(response.status == .serviceUnavailable)
      #expect(response.problem?.reason == "session_unavailable")
      #expect(response.headers[.retryAfter] == "5")
    }
  }
}

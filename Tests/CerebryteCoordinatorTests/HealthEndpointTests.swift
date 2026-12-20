import CerebryteCore
import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func healthReportsOkAndVersion() async throws {
  let app = try Coordinator().application()
  try await app.test(.router) { client in
    try await client.execute(uri: "/health", method: .get) { response in
      #expect(response.status == .ok)
      let body = try JSONDecoder().decode([String: String].self, from: Data(buffer: response.body))
      #expect(body == ["status": "ok", "version": CerebryteVersion.current])
    }
  }
}

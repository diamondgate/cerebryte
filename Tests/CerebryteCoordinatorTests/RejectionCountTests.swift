import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

// Each refusal of the queue is counted once, where the API answers it (docs/operations.md, "Coordinator metrics").

private func api() throws -> CoordinatorAPI { try Coordinator().api() }

/// Refuses a request for `operation` with `problem`, as inside a session, which every signed operation but four needs.
private func refuse(_ problem: APIProblem, in api: CoordinatorAPI, as operation: OperationLabel) async {
  await inSession {
    _ = await api.respond(operation, or: { status, _ in status }) { () async throws(APIProblem) -> Int in
      throw problem
    }
  }
}

@Test(.timeLimit(.minutes(1))) func everyQueueRefusalIsCountedOnceUnderItsOperationAndReason() async throws {
  for rejection in everyQueueRejection {
    let api = try api()
    await refuse(.queue(rejection), in: api, as: .submitJob)
    let reason = Reason(token: rejection.reason)
    #expect(
      api.queue.metrics.series(MetricCatalog.queueRejectionsTotal) == [
        ["operation": "submitJob", "reason": reason.rawValue]: 1
      ], "\(caseName(rejection))")
  }
}

@Test(.timeLimit(.minutes(1))) func aRefusalThatCarriesRostersIsCountedOnce() async throws {
  let api = try api()
  let delivery = RosterDelivery(rosters: [], rosterVersion: 1, checkpoint: nil)
  await refuse(.refusedWithRosters(.staleHeartbeat, delivery, clockReset: nil), in: api, as: .reportHeartbeat)
  #expect(
    api.queue.metrics.series(MetricCatalog.queueRejectionsTotal) == [
      ["operation": "reportHeartbeat", "reason": "stale_heartbeat"]: 1
    ])
}

@Test(.timeLimit(.minutes(1))) func aProblemThatIsNotTheQueuesIsNotCountedAsItsRefusal() async throws {
  let api = try api()
  await refuse(.sessionRequired, in: api, as: .listJobs)
  await refuse(.sessionUnknown, in: api, as: .exchangeSessionFrame)
  #expect(api.queue.metrics.series(MetricCatalog.queueRejectionsTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aHandlerThatSucceedsCountsNothing() async throws {
  let api = try api()
  let answer = await api.respond(.getHealth, or: { status, _ in status }) {
    () async throws(APIProblem) -> Int in 200
  }
  #expect(answer == 200)
  #expect(api.queue.metrics.series(MetricCatalog.queueRejectionsTotal).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aRefusedRequestIsCountedOnceUnderItsRoute() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    try await inSession {
      let first = try await client.post("/jobs", Data("not a signed object".utf8))
      #expect(first.status == .badRequest)
      let second = try await client.post("/nodes/heartbeat", Data("not a signed object".utf8))
      #expect(second.status == .badRequest)
    }
  }
  let counted = coordinator.queue.metrics.series(MetricCatalog.queueRejectionsTotal)
  #expect(counted.values.reduce(0, +) == 2)
  #expect(Set(counted.keys.compactMap { $0["operation"] }) == ["submitJob", "reportHeartbeat"])
}

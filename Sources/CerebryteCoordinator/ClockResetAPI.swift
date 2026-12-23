import CerebryteAPI
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteStorage
import Foundation
import Logging

extension CoordinatorAPI {
  public func publishClockReset(
    _ input: Operations.publishClockReset.Input
  ) async throws -> Operations.publishClockReset.Output {
    let nodeID = input.path.nodeId
    return await respond(
      .publishClockReset, or: Operations.publishClockReset.Output.default, gatedByClock: false
    ) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.requestBodyLimit)
      let own = try await queued { try await queue.coordinatorIdentity() }
      guard own?.nodeID == nodeID else {
        // Holding a reset for another node judges it by the coordinator's clock, so waits for a clock it trusts.
        if let refusal = clockRefusal(of: .publishClockReset) { throw refusal }
        let holding = try await refusedClockReset(for: nodeID) { () async throws(APIProblem) in
          try await queued { try await queue.holdClockReset(object, for: nodeID, outsideASession: admission) }
        }
        return published(nodeID: nodeID, replacing: holding.replacesHighWater, outcome: .held)
      }
      let reset = try await refusedClockReset(for: nodeID) { () async throws(APIProblem) in
        let admission = admission
        let verified = try await queued {
          try queue.verifyClockReset(object, for: nodeID, outsideASession: admission)
        }
        let reset = ClockReset(verified)
        // Before it has any effect. Its signers are the reset's authority, whatever identity names them.
        try await queued { try admission?.charge(.authority) }
        do throws(ClockResetRefusal) {
          try clock.apply(reset, as: nodeID)
        } catch {
          throw .clockResetRefused(error)
        }
        if verified.acceptedUnderDevelopmentKey {
          logger.warning(
            "development_key_accepted", metadata: ["object_type": "\(ObjectType.clockReset.name)"])
        }
        return reset
      }
      queue.metrics.increment(MetricCatalog.clockResetPublishedTotal)
      await clock.carryOutQuarantine(queue: queue, sessions: sessions?.store)
      return published(nodeID: nodeID, replacing: reset.replacesHighWater, outcome: .applied)
    }
  }

  /// Logs `clock_reset_published` and answers with what became of the reset.
  private func published(
    nodeID: String, replacing highWater: Int64,
    outcome: Components.Schemas.ClockResetPublication.outcomePayload
  ) -> Operations.publishClockReset.Output {
    logger.info(
      "clock_reset_published",
      metadata: [
        "node_id": "\(nodeID)", "replaces_high_water": "\(highWater)", "outcome": "\(outcome.rawValue)",
      ])
    return .ok(
      .init(body: .json(.init(node_id: nodeID, replaces_high_water: highWater, outcome: outcome))))
  }

  /// Counts a refused reset, and logs it as `clock_reset_refused`, with the node it names, the reason and how many
  /// were suppressed since, at most once per reason within the window.
  private func refusedClockReset<T>(
    for nodeID: String, _ body: () async throws(APIProblem) -> T
  ) async throws(APIProblem) -> T {
    do {
      return try await body()
    } catch {
      queue.metrics.increment(
        MetricCatalog.clockResetRefusedTotal, labels: [LabelValue(Reason(token: error.reason))])
      if let suppressed = clock.resetRefusalToLog(error.reason) {
        // The path is the requester's: logged only when it could be a roster id.
        logger.info(
          "clock_reset_refused",
          metadata: [
            "node_id": "\(Token.isValid(nodeID) ? nodeID : "invalid")", "reason": "\(error.reason)",
            "suppressed": "\(suppressed)",
          ])
      }
      throw error
    }
  }
}

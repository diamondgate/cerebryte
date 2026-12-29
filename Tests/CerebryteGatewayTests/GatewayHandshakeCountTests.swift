import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// Every hello is counted in `handshakes_total` exactly once, under one result, whichever way the gateway answers it.

/// Each way a hello reaches the gateway: opened; refused by the table itself; refused by the gateway for its clock,
/// its standing or its roster's bound, before the table takes it; refused just after the table took it; and a session
/// ended as its finish opened it.
enum HelloPath: String, CaseIterable, CustomTestStringConvertible {
  case opened, tableRefused, clock, standing, freshness, afterTaken, finish

  var testDescription: String { rawValue }
}

@Test(.timeLimit(.minutes(1)), arguments: HelloPath.allCases)
func everyHelloIsCountedOnce(path: HelloPath) async throws {
  let scene = try GatewayScene()
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let delivery = DeliveredRosters(
    rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: worker))
  let adopting = Mutex<GatewayRoster?>(nil)
  let interleaving = GatewaySessions.Interleaving(afterStandingChecked: {
    if let roster = adopting.withLock({ $0.take() }) { _ = try? roster.receive(delivery) }
  })
  // For the finish: a binding that expires between the hello and the finish, within the pending session's limit.
  let expiring = try scene.changingGateway(of: scene.roster) { identity in
    identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 2)]
  }
  let chain =
    path == .finish ? [scene.fleet.roster, scene.roster, expiring] : [scene.fleet.roster, scene.roster]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), interleaving: interleaving)
  let clock = scene.clock
  let carrier = CountingCarrier(
    InProcessGatewayCarrier(gateway.sessions, from: path == .tableRefused ? .relay : .direct),
    afterOpen: { if path == .finish { clock.advance(by: 5) } })
  var sent = 0
  switch path {
  case .opened, .tableRefused, .afterTaken, .finish:
    if path == .afterTaken { adopting.withLock { $0 = gateway.roster } }
    let phone = try scene.device(
      Fleet.phone, chain: chain, carrier: carrier, clock: ManualClock(scene.clock.unixSeconds))
    _ = try? await phone.listing()
    sent = carrier.hellos
  case .clock, .standing, .freshness:
    switch path {
    case .clock: scene.clock.advance(by: -600)
    case .standing: try gateway.roster.receive(delivery)
    default: scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
    }
    let hello = try SessionInitiator(
      identity: SessionIdentity(id: Fleet.phone, key: scene.fleet.key(Fleet.phone)),
      responder: GatewayScene.gateway, service: .model, roster: scene.roster,
      highestEpochSeen: scene.roster.document.epoch, clock: scene.clock
    ).hello
    #expect(throws: GatewayProblem.self) { try gateway.sessions.open(hello, from: .direct) }
    sent = 1
  }
  let counted = gateway.metrics.series(MetricCatalog.handshakesTotal)
  #expect(sent > 0)
  #expect(counted.values.reduce(0, +) == Double(sent), "\(counted)")
  let expected: [HelloPath: String] = [
    .opened: "opened", .finish: "opened", .tableRefused: "refused", .clock: "refused", .standing: "refused",
    .freshness: "refused", .afterTaken: "unfinished",
  ]
  #expect(counted[["result": try #require(expected[path])]] != nil)
  if path == .finish {
    // The gateway's line, not the device's own, which names its service.
    #expect(
      scene.log.entries("session_refused").filter { $0.metadata["service"] == nil }
        .map { $0.metadata["reason"]?.description } == ["session_unavailable"])
  }
}

/// Carries a device's session to the gateway's table, counting the hellos it sends and running `afterOpen` once each
/// is answered.
private final class CountingCarrier: SessionCarrier {
  let inner: InProcessGatewayCarrier
  let afterOpen: @Sendable () -> Void
  private let sent = Mutex(0)

  init(_ inner: InProcessGatewayCarrier, afterOpen: @escaping @Sendable () -> Void) {
    self.inner = inner
    self.afterOpen = afterOpen
  }

  var hellos: Int { sent.withLock { $0 } }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    sent.withLock { $0 += 1 }
    defer { afterOpen() }
    return try await inner.open(hello)
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> { try await inner.exchange(frame) }
}

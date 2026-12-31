import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Logging
import NIOCore
import NIOPosix
import NIOWebSocket
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteGateway

// The gateway's link end to end (docs/spec/link.md): a real coordinator on a loopback port, the gateway's own dialer
// dialing it, and devices whose sessions with the gateway the coordinator routes over the link, each over the
// coordinator's API. Nothing waits on a ping, a silence or an exchange's wait: the dialer waits by a clock the test
// moves, and the two sides judge time by the fleet's clock.

/// The gateway's link to a real coordinator, and the devices that reach the gateway through it.
@Suite(.timeLimit(.minutes(1))) struct GatewayLinkEndToEndTests {
  /// The provider's routes, a model request read across the link, and a cancel, each settled as the settlement table
  /// says: a read with a wait waits for the bytes it was sent for. Then the session's close, whose 204 reaches the
  /// device though the gateway's `ended` follows it at once.
  @Test(.timeLimit(.minutes(1))) func routesAReadAndACancelAreAnsweredOverTheLink() async throws {
    let provider = SteppedProvider(replies: 2)
    let linked = try await LinkedScene(provider: provider)
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      #expect(try await laptop.session.listing() == .success(["claude-opus", "local-small", "claude-haiku"]))

      let read = try await laptop.session.start(try linked.scene.start())
      let first = try await laptop.session.read(read, from: 0, wait: 20)
      #expect(Data(first.bytes.data) == SteppedProvider.first && first.upstream?.status == 200)
      let waiting = Task { try await laptop.session.read(read, from: SteppedProvider.first.count, wait: 20) }
      try await linked.exchangesInFlight(1)
      provider.release()
      let more = try await value(of: waiting)
      #expect(!more.bytes.data.isEmpty)
      let rest = try await laptop.session.readToEnd(
        read, from: SteppedProvider.first.count + more.bytes.data.count)
      #expect(SteppedProvider.first + Data(more.bytes.data) + rest.bytes == SteppedProvider.whole)
      #expect(rest.last.end?.state == "completed")
      try await linked.settled(1)

      let canceled = try await laptop.session.start(try linked.scene.start())
      #expect(try await laptop.session.read(canceled, from: 0, wait: 20).upstream?.status == 200)
      #expect(try await laptop.session.cancel(canceled))
      try await linked.settled(2)
      let route = try #require(try GatewayScene.routes.routes.first)
      let reservation = ModelRequests.reservation(forBodyOf: opusRequest.count, on: route)
      #expect(
        linked.settlements == [["usage", "\(SteppedProvider.charge)"], ["reservation", "\(reservation)"]])

      // A close is answered 204, then its session's `ended peer_closed` written at once: the device has its 204.
      let wrote = linked.gatewayWrote.count
      await laptop.session.client.close()
      #expect(laptop.carrier.outcomes.last == "none")
      #expect(laptop.log.closeReasons == ["closed"])
      try await eventually {
        linked.gatewayMetric(MetricCatalog.modelLinkEndsSentTotal, ["reason": "peer_closed"]) == 1
      }
      #expect(linked.gatewayWrote.dropFirst(wrote).map(\.kind) == [.answer, .ended])
      #expect(linked.coordinatorLog.entries("gateway_link_closed").isEmpty)
    }
  }

  /// A link that drops with a read in flight ends that read's session on both sides, `link_closed`; the device's
  /// frame is answered `session_unknown`, and its client opens a session again, which no link serves until the gateway
  /// dials again. A session with nothing in flight lives on over the next link, and the read is made again from its
  /// offset in a new session, its bytes running on. The request runs on, settled once, as it would have been.
  @Test(.timeLimit(.minutes(1))) func aDropEndsOnlyTheSessionsWithAnExchangeInFlight() async throws {
    let provider = SteppedProvider(replies: 1)
    let linked = try await LinkedScene(provider: provider)
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      let phone = try linked.device(Fleet.phone)
      #expect(try await phone.session.listing().isSuccess)
      let id = try await laptop.session.start(try linked.scene.start())
      #expect(Data(try await laptop.session.read(id, from: 0, wait: 20).bytes.data) == SteppedProvider.first)
      let reading = try #require(laptop.log.opened.last)
      let held = Task { try await laptop.session.read(id, from: SteppedProvider.first.count, wait: 25) }
      try await linked.exchangesInFlight(1)

      try linked.drop()
      let refusal = await #expect(throws: (any Error).self) { try await value(of: held) }
      #expect(refusal.flatMap(refusedReason) == "responder_unavailable")
      #expect(laptop.log.closeReasons == ["session_unknown"])
      #expect(linked.gatewayCloseReasons(of: reading) == ["link_closed"])
      #expect(linked.coordinatorCloseReasons(of: reading) == ["link_closed"])
      #expect(try await linked.gatewayLine("model_link_closed")["reason"] == "dropped")

      try await linked.dialAgain()
      #expect(try await phone.session.listing().isSuccess)
      #expect(phone.log.opened.count == 1)
      #expect(linked.gatewayCloseReasons(of: try #require(phone.log.opened.first)).isEmpty)
      provider.release()
      let rest = try await laptop.session.readToEnd(id, from: SteppedProvider.first.count)
      #expect(SteppedProvider.first + rest.bytes == SteppedProvider.whole)
      #expect(laptop.log.opened.count == 2)
      try await linked.settled(1)
      #expect(linked.settlements == [["usage", "\(SteppedProvider.charge)"]])
    }
  }

  /// A second process signing in with the gateway's key replaces its link: the coordinator closes it with `1000` and
  /// the text `replaced`, which the gateway logs, and the gateway dials again only once it has let that link go and
  /// waited, then replaces the other. A session with nothing in flight lives on over the gateway's next link.
  @Test(.timeLimit(.minutes(1))) func aLinkReplacedByAnotherSignInIsDialedAgainAfterItsTeardown() async throws
  {
    let linked = try await LinkedScene()
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      #expect(try await laptop.session.listing().isSuccess)
      let other = try await SecondDialer.dial(linked.port, group: linked.group)
      #expect(try await other.signIn(try linked.signIn()) == LinkReply(status: 200, body: Data()))

      let closed = try await linked.gatewayLine("model_link_closed")
      #expect(closed["reason"] == "replaced" && closed["sent_by"] == "listener" && closed["code"] == "1000")
      #expect(closed["next"] == "retry" && closed["tier"] == "normal")
      try await linked.waitingToDial()
      #expect(linked.coordinatorLog.entries("gateway_link_signed_in").count == 2)
      try await linked.dialAgain()
      let replaced = try await other.closed()
      #expect(replaced?.code == 1000 && replaced?.text == "replaced")
      let signedIn = linked.coordinatorLog.entries("gateway_link_signed_in").map(\.metadata)
      #expect(signedIn.map { $0["replaced"] } == ["false", "true", "true"])

      #expect(try await laptop.session.listing().isSuccess)
      #expect(laptop.log.opened.count == 1)
      #expect(linked.coordinatorLog.entries("session_closed").isEmpty)
      try await other.close()
    }
  }

  /// An answer the coordinator cannot pass on, here a response whose header names another counter, ends its session
  /// there, `answer_lost`, which the gateway is told and ends its own copy for, with no end left unknown. The device
  /// opens a session again, and the model request is still read.
  @Test(.timeLimit(.minutes(1))) func anAnswerLostEndsItsSessionOnBothSidesAndHeals() async throws {
    let provider = SteppedProvider(replies: 1)
    provider.release()
    let linked = try await LinkedScene(provider: provider)
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      let id = try await laptop.session.start(try linked.scene.start())
      let whole = try await laptop.session.readToEnd(id, from: 0)
      #expect(whole.bytes == SteppedProvider.whole)
      let lost = try #require(laptop.log.opened.last)

      linked.rewriteNext { message in
        guard case .answer(let requestID, let reply) = message, reply.status == 200 else { return nil }
        var body = reply.body
        // The counter's first byte: the last four of the header.
        body[body.startIndex + Frame.headerCount - 4] ^= 0x80
        return .answer(requestID: requestID, LinkReply(status: 200, body: body))
      }
      let again = try await laptop.session.readToEnd(id, from: 0)
      #expect(again.bytes == SteppedProvider.whole)
      #expect(linked.coordinatorCloseReasons(of: lost) == ["answer_lost"])
      #expect(linked.gatewayCloseReasons(of: lost) == ["listener_ended"])
      let ended = try #require(
        linked.scene.log.lines("session_closed").first { $0["session_id"] == "\(lost)" })
      #expect(ended["listener_reason"] == "answer_lost")
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkEndsReceivedTotal, ["reason": "answer_lost"]) == 1)
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkUnknownSessionEndsTotal) == nil)
      #expect(laptop.log.closeReasons == ["session_unknown"])
      #expect(laptop.log.opened.count == 2)
      #expect(linked.coordinatorLog.entries("gateway_link_closed").isEmpty)
    }
  }

  /// The gateway tells no end it makes to make room for a newer hello, as `evicted` is the coordinator's: the link
  /// stays up, and the coordinator's copy heals at its next frame. An `ended evicted` from the gateway, sent here in
  /// place of a `peer_closed`, is one from the wrong side, which the coordinator closes the link for with `1002`.
  @Test(.timeLimit(.minutes(1))) func anEndedFromTheWrongSideClosesTheLinkWith1002() async throws {
    var settings = LinkedScene.settings
    settings.sessions.perIdentity = 2
    let linked = try await LinkedScene(settings: settings)
    try await linked.run {
      let devices = try (0..<3).map { _ in try linked.device(Fleet.laptop) }
      // A second apart, so the first is the longest idle, the one the third's hello ends.
      for device in devices {
        #expect(try await device.session.listing().isSuccess)
        linked.scene.clock.advance(by: 1)
      }
      let evicted = try #require(devices[0].log.opened.first)
      #expect(linked.gatewayCloseReasons(of: evicted) == ["evicted"])
      #expect(linked.coordinatorCloseReasons(of: evicted).isEmpty)
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkEndsSentTotal, ["reason": "evicted"]) == nil)

      #expect(try await devices[0].session.listing().isSuccess)
      #expect(linked.coordinatorCloseReasons(of: evicted) == ["responder_ended"])
      #expect(devices[0].log.closeReasons == ["session_unknown"])
      #expect(linked.gatewayLines("model_link_closed").isEmpty)
      #expect(linked.coordinatorLog.entries("gateway_link_closed").isEmpty)

      linked.rewriteNext { message in
        guard case .ended(let requestID, let sessionID, "peer_closed") = message else { return nil }
        return .ended(requestID: requestID, sessionID: sessionID, reason: "evicted")
      }
      await devices[2].session.client.close()
      let closed = try await linked.gatewayLine("model_link_closed")
      #expect(closed["sent_by"] == "listener" && closed["code"] == "1002")
      try await eventually { !linked.coordinatorLog.entries("gateway_link_closed").isEmpty }
      let listener = try #require(linked.coordinatorLog.entries("gateway_link_closed").first?.metadata)
      #expect(listener["reason"] == "protocol_error" && listener["code"] == "1002")
    }
  }

  /// A roster that changes a device's entry, adopted by the gateway, then by the coordinator, ends its session on
  /// both. The gateway's `ended roster_changed` waits behind the answer of the read in flight; the coordinator's
  /// crosses it, frees that read's place, so the gateway's is never written, and is counted as one for a session the
  /// gateway no longer holds. No link closes.
  @Test(.timeLimit(.minutes(1))) func endsThatCrossOnARosterChangeEndTheSessionAndCloseNothing() async throws
  {
    let provider = SteppedProvider(replies: 1)
    let linked = try await LinkedScene(provider: provider)
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      let id = try await laptop.session.start(try linked.scene.start())
      #expect(Data(try await laptop.session.read(id, from: 0, wait: 20).bytes.data) == SteppedProvider.first)
      let crossed = try #require(laptop.log.opened.last)
      let held = Task { try await laptop.session.read(id, from: SteppedProvider.first.count, wait: 25) }
      try await linked.exchangesInFlight(1)

      let relabeled = try linked.scene.fleet.successor(of: linked.scene.roster) { document in
        for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
          document.identities[index].labels.append("moved")
        }
      }
      try linked.gatewayAdopts(relabeled)
      #expect(linked.gatewayCloseReasons(of: crossed) == ["roster_entry_changed"])
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkEndsSentTotal, ["reason": "roster_changed"]) == nil)
      // The roster alone ends the session at the coordinator, and the device, opening one again, would read it
      // without its checkpoint, as stale: it reads the directory only once the checkpoint is published too.
      laptop.carrier.holdDirectory()
      defer { laptop.carrier.releaseDirectory() }
      try await linked.coordinatorPublishes(relabeled)
      laptop.carrier.releaseDirectory()
      try await eventually { linked.gatewayMetric(MetricCatalog.modelLinkUnknownSessionEndsTotal) == 1 }
      #expect(linked.coordinatorCloseReasons(of: crossed) == ["roster_entry_changed"])
      #expect(
        linked.gatewayMetric(MetricCatalog.modelLinkEndsReceivedTotal, ["reason": "roster_changed"]) == 1)
      #expect(
        linked.gatewayMetric(MetricCatalog.modelLinkExchangesTotal, ["kind": "frame", "result": "ended"]) == 1
      )

      provider.release()
      let rest = try await value(of: held)
      #expect(Data(rest.bytes.data).count > 0)
      #expect(laptop.log.closeReasons == ["session_unknown"])
      #expect(linked.gatewayLines("model_link_closed").isEmpty)
      #expect(linked.coordinatorLog.entries("gateway_link_closed").isEmpty)
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkUp) == 1)
    }
  }

  /// A gateway that leaves serving tells the coordinator `ended roster_changed` for each session it held before it
  /// closes its link with `1000`, `not_serving`: as a roster it adopts ends its standing, or as a request finds its
  /// binding expired, whose own session's end follows that request's answer on the link.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func leavingServingTellsEachEndBeforeTheLinkCloses(atARequest: Bool) async throws {
    let linked = try await LinkedScene()
    try await linked.run {
      let laptop = try linked.device(Fleet.laptop)
      let phone = try linked.device(Fleet.phone)
      #expect(try await laptop.session.listing().isSuccess)
      #expect(try await phone.session.listing().isSuccess)
      let scene = linked.scene
      let wrote = linked.gatewayWrote.count
      if atARequest {
        try linked.gatewayAdopts(
          try scene.changingGateway(of: scene.roster) { identity in
            identity.bindings = [GatewayScene.binding("model-gateway", expires: scene.clock.unixSeconds + 30)]
          })
        scene.clock.advance(by: 60)
        // The answer reaches the device though the session's `ended` follows it at once.
        #expect(try await laptop.session.listing() == .failure(ListingRefusal(503, "session_unavailable")))
      } else {
        try linked.gatewayAdopts(
          try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] })
      }

      let closed = try await linked.gatewayLine("model_link_closed")
      #expect(closed["sent_by"] == "dialer" && closed["code"] == "1000" && closed["reason"] == "not_serving")
      // What the gateway wrote from then on, in order, none of it after its close: the phone's `ended` at once, and at
      // a request that request's answer before the laptop's.
      #expect(
        linked.gatewayWrote.dropFirst(wrote).map(\.kind)
          == (atARequest ? [.ended, .answer, .ended] : [.ended, .ended]))
      try await eventually { !linked.coordinatorLog.entries("gateway_link_closed").isEmpty }
      let sessions = [laptop, phone].compactMap(\.log.opened.first)
      #expect(sessions.count == 2)
      let lines = linked.coordinatorLog.all
      let linkClosed = try #require(lines.firstIndex { $0.message == "gateway_link_closed" })
      #expect(lines[linkClosed].metadata["peer_code"] == "1000")
      for session in sessions {
        let index = lines.firstIndex {
          $0.message == "session_closed" && $0.metadata["session_id"] == "\(session)"
        }
        #expect(index.map { $0 < linkClosed } == true, "\(session)")
        #expect(index.map { lines[$0].metadata["reason"] } == "responder_ended")
        #expect(index.map { lines[$0].metadata["responder_reason"] } == "roster_changed")
      }
      #expect(linked.gatewayMetric(MetricCatalog.modelLinkEndsSentTotal, ["reason": "roster_changed"]) == 2)
      _ = try await linked.gatewayLine("model_link_parked")
    }
  }
}

// MARK: The scene

/// A coordinator, its application served on a loopback port of its own, whose roster binds the gateway to
/// `model-gateway` and the devices to `model-user`; the gateway, sending to a provider over no network, its own dialer
/// dialing that port; and the devices that open sessions with the gateway through the coordinator's API. Both sides
/// judge time by the fleet's clock; the dialer waits by a clock of its own the test moves.
final class LinkedScene: Sendable {
  let scene: GatewayScene
  let gateway: Gateway
  let queue: JobQueue
  let coordinatorLog = CapturedLog()
  /// What the dialer waits by between dials, and for `model_link_down`.
  let dialClock = ManualSleepClock()
  let group: MultiThreadedEventLoopGroup
  private let settings: GatewaySettings
  private let clockGuard: ClockGuard
  private let hooks = Hooks()
  private let listening = Mutex<Int?>(nil)
  private let devices = Mutex<[DeviceSession]>([])

  /// The gateway's settings in the scenes: `model_link_down` far enough off that its wait does not end in a test, so
  /// the dialer's clock's sleepers are that wait's and the dialer's.
  static var settings: GatewaySettings {
    var settings = GatewaySettings()
    settings.linkDownAlertSeconds = GatewaySettings.linkDownAlertRange.upperBound
    return settings
  }

  init(
    settings: GatewaySettings = LinkedScene.settings, provider: SteppedProvider = SteppedProvider(replies: 0)
  ) async throws {
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    self.group = group
    var made = false
    // A scene not made is never run, which would shut its event loops down.
    defer { if !made { group.shutdownGracefully { _ in } } }
    scene = try GatewayScene()
    self.settings = settings
    gateway = try scene.composed(on: try scene.enrolled(), settings: settings, upstream: provider)
    let database = try inMemoryCoordinatorDatabase(at: scene.clock.unixSeconds)
    clockGuard = try NodeClocks.coordinator(following: scene.clock).clockGuard(on: database)
    let clockGuard = clockGuard
    queue = JobQueue(
      database: database, roster: RosterHolder(fleet: scene.fleet.fleetTrust), clock: clockGuard.clock,
      sleeper: ManualSleepClock(), metrics: .forTests(), latestClockReset: { clockGuard.latestReset })
    try await coordinatorAdopts(scene.fleet.roster)
    try await coordinatorAdopts(scene.roster)
    let pinning = try await queue.pinCoordinatorIdentity(
      nodeID: GatewayScene.coordinator, publicKey: scene.coordinatorKey.publicKey, requestID: UUID())
    guard case .pinned = pinning else { throw LinkedSceneError.notPinned }
    made = true
  }

  /// The port the coordinator listens on.
  var port: Int { listening.withLock { $0 } ?? 0 }

  /// Serves the coordinator, dials it from the gateway, and runs `body` once the gateway's link is signed in; then
  /// closes each device's session, stops the dialer, the gateway's requests and the coordinator, and shuts the event
  /// loops down, however `body` ends.
  func run(_ body: () async throws -> Void) async throws {
    let key = scene.coordinatorKey
    let application = try CoordinatorServer.makeApplication(
      queue: queue, clockGuard: clockGuard,
      alerts: AlertSink(metrics: queue.metrics, clock: clockGuard.clock, logger: coordinatorLog.logger),
      configuration: .init(host: "127.0.0.1", port: 0), responderKey: { _ in key },
      logger: coordinatorLog.logger, onServerRunning: { [self] port in self.listening.withLock { $0 = port } }
    )
    let serving = Task<Void, any Error> { try await application.run() }
    var dialing: Task<Void, Never>?
    var failure: (any Error)?
    do {
      try await eventually { self.listening.withLock { $0 } != nil }
      let dialer = LinkDialer(
        gateway: gateway, target: LinkTarget(host: "127.0.0.1", port: port), settings: settings,
        alerts: AlertSink(
          metrics: gateway.metrics, clock: gateway.clock.clockGuard.clock, logger: scene.log.logger),
        logger: scene.log.logger, timer: LinkTimer(dialClock), refreshRoster: {}, random: { 0 },
        interleaving: hooks.interleaving, group: group)
      dialing = Task { await dialer.run() }
      try await signedIn(1)
      try await body()
    } catch {
      failure = error
    }
    for device in devices.withLock({ $0 }) {
      let client = device.client
      _ = try? await value(of: Task<Void, any Error> { await client.close() })
    }
    if let dialing {
      dialing.cancel()
      _ = try? await value(of: Task<Void, any Error> { await dialing.value })
    }
    gateway.requests.endAll(because: .stopped)
    gateway.upstream.close()
    serving.cancel()
    _ = try? await value(of: serving)
    try await group.shutdownGracefully()
    if let failure { throw failure }
  }

  // MARK: The devices

  /// A device's session with the gateway as `id`, over the coordinator's API, logging apart from either side, and
  /// its carrier.
  func device(_ id: String) throws -> (session: DeviceSession, log: CapturedLog, carrier: DeviceCarrier) {
    let log = CapturedLog()
    let carrier = DeviceCarrier(
      APICarrier(address: try CoordinatorAddress("http://127.0.0.1:\(port)"), logger: log.logger))
    let session = try scene.device(id, carrier: carrier, logger: log.logger)
    devices.withLock { $0.append(session) }
    return (session, log, carrier)
  }

  // MARK: The link

  /// Waits until the `count`th sign-in passed, on both sides.
  func signedIn(_ count: Int) async throws {
    try await eventually { gatewayLines("model_link_signed_in").count >= count }
    try await eventually { coordinatorLog.entries("gateway_link_signed_in").count >= count }
    try await eventually { queue.metrics.value(MetricCatalog.gatewayLinks) == 1 }
  }

  /// Waits until the dialer waits before its next dial, beside `model_link_down`'s wait.
  func waitingToDial() async throws { try await eventually { dialClock.sleeperCount == 2 } }

  /// Lets the dialer's wait pass, once it waits, and waits for the sign-in of the link it dials.
  func dialAgain() async throws {
    try await waitingToDial()
    let signedIns = gatewayLines("model_link_signed_in").count
    dialClock.advance(by: .seconds(settings.linkRetryInitialSeconds))
    try await eventually { gatewayLines("model_link_signed_in").count > signedIns }
    try await eventually {
      coordinatorLog.entries("gateway_link_signed_in").last?.metadata["node_id"] == "\(GatewayScene.gateway)"
    }
    try await eventually { queue.metrics.value(MetricCatalog.gatewayLinks) == 1 }
  }

  /// Closes the gateway's link's connection with no close sent, as a network drop would.
  func drop() throws {
    let connection = try #require(hooks.connections.last)
    connection.close(promise: nil)
  }

  /// Writes the next message of the gateway's exchanges that `rewrite` changes, a non-nil answer, in its place, as a
  /// defect would; those before it and after it are written as they are.
  func rewriteNext(_ rewrite: @escaping @Sendable (LinkMessage) -> LinkMessage?) {
    hooks.rewriteNext(rewrite)
  }

  /// A sign-in signed now as the gateway signs its own, with its key, for a second process of the same identity.
  func signIn() throws -> Data {
    let signer = RosterKeySigner(
      id: GatewayScene.gateway, key: scene.gatewayKey, fleetID: scene.roster.document.fleetID,
      clock: scene.clock)
    return try signer.sign(
      .gatewaySignIn, body: GatewaySignIn.Body(service: GatewaySignIn.modelService),
      rosterVersion: scene.roster.rosterVersion, epoch: scene.roster.document.epoch,
      lifetime: GatewaySignIn.maximumLifetime, audience: GatewaySignIn.audience
    ).encoded
  }

  /// Waits until the gateway's exchanges in flight on its link are `count`.
  func exchangesInFlight(_ count: Int) async throws {
    try await eventually { gatewayMetric(MetricCatalog.modelLinkExchangesInFlight) == Double(count) }
  }

  // MARK: Rosters

  /// The gateway adopts `roster` as its directory would deliver it.
  func gatewayAdopts(_ roster: VerifiedRoster) throws {
    _ = try gateway.roster.receive(
      DeliveredRosters(
        rosters: [roster.encoded], rosterVersion: roster.rosterVersion,
        checkpoint: try scene.fleet.checkpoint(of: roster)))
  }

  /// The coordinator adopts `roster`, and a checkpoint of it, before it serves.
  private func coordinatorAdopts(_ roster: VerifiedRoster) async throws {
    _ = try await queue.publishRoster(roster.encoded)
    _ = try await queue.publishCheckpoint(try scene.fleet.checkpoint(of: roster))
  }

  /// Publishes `roster`, then a checkpoint of it, through the coordinator's API, as an operator does: what it ends
  /// ends as it is adopted.
  func coordinatorPublishes(_ roster: VerifiedRoster) async throws {
    let client = TestClient(host: "127.0.0.1", port: port, configuration: .init(timeout: .seconds(20)))
    client.connect()
    let type = "application/vnd.cerebryte.signed-object"
    let accepted: Result<Bool, any Error>
    do {
      let published = try await client.put(
        "/roster", headers: [.contentType: type], body: ByteBuffer(bytes: roster.encoded))
      let checkpointed = try await client.put(
        "/roster/checkpoint", headers: [.contentType: type],
        body: ByteBuffer(bytes: try scene.fleet.checkpoint(of: roster)))
      accepted = .success(published.status == .ok && checkpointed.status == .ok)
    } catch {
      accepted = .failure(error)
    }
    try await client.shutdown()
    #expect(try accepted.get())
  }

  // MARK: Reading

  /// Each message the exchanges had the gateway write on its links, in order: none after a link's close.
  var gatewayWrote: [LinkMessage] { hooks.written }

  func gatewayMetric(_ family: MetricFamily, _ labels: [String: String] = [:]) -> Double? {
    gateway.metrics.value(family, labels)
  }

  /// The metadata of each line `message` the gateway logged, not an alert raised under the same token.
  func gatewayLines(_ message: String) -> [Logger.Metadata] {
    scene.log.lines(message).filter { $0["alert"] == nil }
  }

  /// The metadata of the first line `message` the gateway logged, waited for.
  func gatewayLine(_ message: String) async throws -> Logger.Metadata {
    try await eventually { !gatewayLines(message).isEmpty }
    return try #require(gatewayLines(message).first)
  }

  /// Why the gateway's table ended session `id`, each time it did.
  func gatewayCloseReasons(of id: String) -> [String] { scene.log.closeReasons(of: id) }

  /// Why the coordinator's table ended its copy of session `id`, each time it did.
  func coordinatorCloseReasons(of id: String) -> [String] { coordinatorLog.closeReasons(of: id) }

  /// Waits until `count` model requests were settled.
  func settled(_ count: Int) async throws {
    try await eventually { scene.log.lines("model_request_settled").count >= count }
  }

  /// The basis and the charge of each settlement, in order.
  var settlements: [[String]] {
    scene.log.lines("model_request_settled").map { [$0["basis"], $0["charged"]].map { "\($0 ?? "")" } }
  }
}

enum LinkedSceneError: Error {
  case notPinned
}

/// The dialer's points of interleaving, as the scene sets them: each connection kept, to drop, and the next message
/// a test rewrites.
private final class Hooks: Sendable {
  private let state = Mutex<
    (connections: [any Channel], rewrite: (@Sendable (LinkMessage) -> LinkMessage?)?, written: [LinkMessage])
  >(([], nil, []))

  var connections: [any Channel] { state.withLock { $0.connections } }

  /// Each message the exchanges had the gateway write, as written, in order.
  var written: [LinkMessage] { state.withLock { $0.written } }

  func rewriteNext(_ rewrite: @escaping @Sendable (LinkMessage) -> LinkMessage?) {
    state.withLock { $0.rewrite = rewrite }
  }

  var interleaving: DialedLink.Interleaving {
    var interleaving = DialedLink.Interleaving()
    interleaving.added = { [self] channel in state.withLock { $0.connections.append(channel) } }
    interleaving.replying = { [self] message in
      state.withLock { state in
        let rewritten = state.rewrite?(message)
        if rewritten != nil { state.rewrite = nil }
        state.written.append(rewritten ?? message)
        return rewritten ?? message
      }
    }
    return interleaving
  }
}

/// A device's carrier, recording what each frame it sends is answered: `frame`, `none` for an answer with no frame,
/// such as a close's 204, or `refused` and the reason. Its directory reads can be held, to wait for the test.
final class DeviceCarrier: SessionCarrier {
  private let inner: any SessionCarrier
  private let state = Mutex<(outcomes: [String], holding: Bool, held: [CheckedContinuation<Void, Never>])>(
    ([], false, []))

  init(_ inner: any SessionCarrier) { self.inner = inner }

  /// What each frame was answered, in order.
  var outcomes: [String] { state.withLock { $0.outcomes } }

  /// Holds each directory read from now on, until ``releaseDirectory()``.
  func holdDirectory() { state.withLock { $0.holding = true } }

  /// Lets each directory read held go on, and holds none from now on.
  func releaseDirectory() {
    let held = state.withLock { state in
      defer {
        state.held = []
        state.holding = false
      }
      return state.held
    }
    for read in held { read.resume() }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    await withCheckedContinuation { (read: CheckedContinuation<Void, Never>) in
      let now = state.withLock { state in
        if state.holding { state.held.append(read) }
        return !state.holding
      }
      if now { read.resume() }
    }
    return try await inner.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await inner.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await inner.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let answer = try await inner.exchange(frame)
    let outcome =
      switch answer {
      case .answer(.some): "frame"
      case .answer(nil): "none"
      case .refused(let problem): "refused \(problem.reason)"
      }
    state.withLock { $0.outcomes.append(outcome) }
    return answer
  }
}

/// The provider over no network: each request is answered 200 with a stream that reports its usage, the part before
/// its usage at once, and the rest only once the test lets it go on, as a provider still generating holds the rest.
final class SteppedProvider: UpstreamTransport {
  /// The whole stream, and what it is charged: 1,000 input tokens at 3 USD a million and 500 output at 15.
  static let whole = Data(stream().utf8)
  static let charge = 10_500
  /// What is sent at once: everything before the usage.
  static let first = Data((stream().components(separatedBy: "event: message_delta").first ?? "").utf8)

  private let state: Mutex<(left: Int, sent: Int, released: Int)>

  /// - Parameter replies: how many requests are answered; past them the provider cannot be reached.
  init(replies: Int) { state = Mutex((replies, 0, 0)) }

  /// Lets the oldest reply held go on to its end.
  func release() { state.withLock { $0.released += 1 } }

  func send(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply {
    let index = try state.withLock { state in
      guard state.left > 0 else { throw URLError(.cannotConnectToHost) }
      state.left -= 1
      defer { state.sent += 1 }
      return state.sent
    }
    let body = AsyncThrowingStream<Data, any Error> { continuation in
      let task = Task { [self] in
        continuation.yield(Self.first)
        while self.state.withLock({ $0.released <= index }) {
          guard (try? await Task.sleep(for: .milliseconds(1))) != nil else {
            return continuation.finish(throwing: CancellationError())
          }
        }
        continuation.yield(Self.whole.dropFirst(Self.first.count))
        continuation.finish()
      }
      continuation.onTermination = { _ in task.cancel() }
    }
    return UpstreamReply(status: 200, headers: ["content-type": "text/event-stream"], body: body, cancel: {})
  }
}

/// A second process signing in as the gateway, with its key, over a WebSocket of the test's own: it upgrades, signs
/// in, and keeps the close the coordinator sends it.
final class SecondDialer: Sendable {
  private let channel: any Channel
  private let frames: AsyncStream<WebSocketFrame>

  private init(channel: any Channel, frames: AsyncStream<WebSocketFrame>) {
    self.channel = channel
    self.frames = frames
  }

  /// Dials the link on loopback `port` and upgrades.
  static func dial(_ port: Int, group: any EventLoopGroup) async throws -> SecondDialer {
    let (frames, continuation) = AsyncStream<WebSocketFrame>.makeStream()
    let upgraded = Mutex<EventLoopFuture<Void>?>(nil)
    let channel = try await ClientBootstrap(group: group).channelInitializer { channel in
      channel.eventLoop.makeCompletedFuture {
        let upgrade = RawUpgrade(authority: "127.0.0.1:\(port)", frames: continuation, on: channel.eventLoop)
        upgraded.withLock { $0 = upgrade.upgraded.futureResult }
        try channel.pipeline.syncOperations.addHandler(upgrade)
      }
    }.connect(host: "127.0.0.1", port: port).get()
    let future = try #require(upgraded.withLock { $0 })
    try await value(of: Task { try await future.get() })
    return SecondDialer(channel: channel, frames: frames)
  }

  /// Sends `signIn` and answers its answer.
  func signIn(_ signIn: Data) async throws -> LinkReply? {
    try await send(.signIn(signIn))
    while let frame = try await next() {
      guard frame.opcode == .binary else { continue }
      guard
        case .signInAnswer(let reply) = try LinkMessage(
          decoding: Data(frame.data.readableBytesView), sentBy: .listener)
      else { return nil }
      return reply
    }
    return nil
  }

  /// The code and text of the close the coordinator sent, answered with its code.
  func closed() async throws -> (code: UInt16?, text: String)? {
    while let frame = try await next() {
      guard frame.opcode == .connectionClose else { continue }
      var data = frame.data
      let code = data.readWebSocketErrorCode().map { UInt16(webSocketErrorCode: $0) }
      let text = data.readString(length: data.readableBytes) ?? ""
      var echo = channel.allocator.buffer(capacity: 2)
      if let code { echo.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(code))) }
      try? await channel.writeAndFlush(
        WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: echo))
      return (code, text)
    }
    return nil
  }

  func close() async throws { try? await channel.close() }

  private func send(_ message: LinkMessage) async throws {
    try await channel.writeAndFlush(
      WebSocketFrame(
        fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(bytes: try message.encoded())))
  }

  /// The next frame the coordinator sent, nil once the connection closed, waited for no longer than ``testWaitLimit``.
  private func next() async throws -> WebSocketFrame? {
    let frames = frames
    return try await value(
      of: Task {
        var iterator = frames.makeAsyncIterator()
        return await iterator.next()
      })
  }
}

/// Asks for the link's upgrade in bytes of its own, and on a `101` turns the connection to WebSocket frames.
private final class RawUpgrade: ChannelInboundHandler, RemovableChannelHandler {
  typealias InboundIn = ByteBuffer
  typealias OutboundOut = ByteBuffer

  let upgraded: EventLoopPromise<Void>
  private let authority: String
  private let frames: AsyncStream<WebSocketFrame>.Continuation
  private var buffer = ByteBuffer()
  private var done = false

  init(authority: String, frames: AsyncStream<WebSocketFrame>.Continuation, on eventLoop: any EventLoop) {
    self.authority = authority
    self.frames = frames
    upgraded = eventLoop.makePromise()
  }

  func channelActive(context: ChannelHandlerContext) {
    let key = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    let request = [
      "GET \(Link.gatewayPath) HTTP/1.1", "Host: \(authority)", "Upgrade: websocket", "Connection: Upgrade",
      "Sec-WebSocket-Key: \(key)", "Sec-WebSocket-Version: 13", "Sec-WebSocket-Protocol: \(Link.subprotocol)",
      "Content-Length: 0", "", "",
    ].joined(separator: "\r\n")
    context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: request)), promise: nil)
    context.fireChannelActive()
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    var bytes = unwrapInboundIn(data)
    buffer.writeBuffer(&bytes)
    let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
    guard let end = text.range(of: "\r\n\r\n") else { return }
    buffer.moveReaderIndex(forwardBy: text.utf8.distance(from: text.startIndex, to: end.upperBound))
    guard text.hasPrefix("HTTP/1.1 101") else { return fail(context, NotUpgraded()) }
    do {
      try context.pipeline.syncOperations.addHandlers(
        [
          WebSocketFrameEncoder(),
          ByteToMessageHandler(WebSocketFrameDecoder(maxFrameSize: LinkMessage.maximumCount)),
          FrameSink(frames),
        ], position: .after(self))
    } catch {
      return fail(context, error)
    }
    done = true
    upgraded.succeed(())
    let rest = buffer
    buffer = ByteBuffer()
    if rest.readableBytes > 0 { context.fireChannelRead(NIOAny(rest)) }
    context.pipeline.syncOperations.removeHandler(self, promise: nil)
  }

  func channelInactive(context: ChannelHandlerContext) {
    if !done { fail(context, NotUpgraded()) }
    context.fireChannelInactive()
  }

  func errorCaught(context: ChannelHandlerContext, error: any Error) { fail(context, error) }

  private func fail(_ context: ChannelHandlerContext, _ error: any Error) {
    guard !done else { return }
    done = true
    frames.finish()
    upgraded.fail(error)
    context.close(promise: nil)
  }
}

struct NotUpgraded: Error {}

// MARK: Reading what happened

extension DeviceSession {
  /// Starts `start`, naming the allowed version: its request id.
  fileprivate func start(_ start: Data) async throws -> String {
    try await api.startModelRequest(
      query: .init(version: allowedVersion),
      body: .application_vnd_period_cerebryte_period_model_hyphen_start(HTTPBody(start))
    ).accepted.body.json.request_id
  }

  fileprivate func read(
    _ id: String, from offset: Int, wait: Int64
  ) async throws -> Components.Schemas.ModelStream {
    try await api.readModelStream(
      path: .init(request_id: id), query: .init(offset: Int64(offset), wait: wait)
    )
    .ok.body.json
  }

  /// Reads `id` from `offset` until a read gives its end: every byte, and the last read.
  fileprivate func readToEnd(
    _ id: String, from offset: Int
  ) async throws -> (bytes: Data, last: Components.Schemas.ModelStream) {
    var bytes = Data()
    for _ in 0..<40 {
      let read = try await self.read(id, from: offset + bytes.count, wait: 2)
      bytes += Data(read.bytes.data)
      if read.end != nil { return (bytes, read) }
    }
    throw NotEnded()
  }

  /// Whether the cancel of `id` was answered 204.
  fileprivate func cancel(_ id: String) async throws -> Bool {
    try await api.cancelModelRequest(path: .init(request_id: id)) == .noContent(.init())
  }
}

extension CapturedLog {
  /// The metadata of each line `message`, in order.
  func lines(_ message: String) -> [Logger.Metadata] { entries(message).map(\.metadata) }

  /// The ids of the sessions a client's log says it opened, in order.
  var opened: [String] { lines("session_opened").compactMap { $0["session_id"].map { "\($0)" } } }

  /// Why each session a client's log says it closed ended, in order.
  var closeReasons: [String] { lines("session_closed").compactMap { $0["reason"].map { "\($0)" } } }

  /// Why session `id` ended, each time a session table logged it.
  func closeReasons(of id: String) -> [String] {
    lines("session_closed").filter { $0["session_id"] == "\(id)" }.compactMap { $0["reason"].map { "\($0)" } }
  }
}

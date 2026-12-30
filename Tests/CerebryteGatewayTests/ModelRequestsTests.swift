import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import OpenAPIRuntime
import Testing

@testable import CerebryteGateway

// Starting, reading and cancelling a model request (docs/spec/gateway.md, "Model requests"), over a fake transport:
// nothing reaches a network.

/// A provider request the scene's `claude-opus` route takes.
let opusRequest = Data(
  #"{"model":"model-large","max_tokens":10,"stream":true,"messages":[{"role":"user","content":"hi"}]}"#.utf8)

/// The version the scene's routes allow.
let allowedVersion = "2023-06-01"

extension GatewayScene {
  /// A start body by `signer`: its `model-request` object, signed under `roster`, by default the scene's, with a fresh
  /// salt, bound to `provider`; with `presence`, also by `presenceKey`, by default the laptop's.
  func start(
    by signer: String = Fleet.laptop, key: SoftwareCompositeSigningKey? = nil, route: String = "claude-opus",
    provider: Data = opusRequest, maxCost: Int64 = 10_000_000, issuedAt: Int64? = nil, lifetime: Int64 = 120,
    presence: Bool = false, presenceKey: SoftwareCompositeSigningKey? = nil,
    uniqueID: UUID = SignedObjectHeader.newUniqueID(), audience: String? = nil, roster: VerifiedRoster? = nil
  ) throws -> Data {
    let roster = roster ?? self.roster
    let salt = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
    let body = try JSONEncoder().encode(
      ModelRequestObject.Body(
        route: route,
        bodyDigest: ModelRequestObject.bodyDigest(salt: salt, body: provider).base64EncodedString(),
        maxCost: maxCost))
    let object = try fleet.sign(
      .modelRequest, body: body, by: signer, issuedAt: issuedAt, lifetime: lifetime,
      audience: audience ?? gatewayID,
      uniqueID: uniqueID, epoch: roster.document.epoch, rosterVersion: roster.rosterVersion,
      signingKey: key, presenceKey: presence ? presenceKey ?? fleet.laptopPresenceKey : nil)
    return withUnsafeBytes(of: UInt32(object.count).bigEndian) { Data($0) } + object + salt + provider
  }
}

extension ComposedGateway {
  /// Starts `start` for `peer`, naming the allowed version.
  func start(_ start: Data, by peer: String = Fleet.laptop, betas: [String] = []) -> Result<
    UUID, GatewayProblem
  > {
    requests.start(start, version: allowedVersion, betas: betas, by: peer)
  }

  /// Reads `id` for `peer` from `offset` until a read gives its end: every byte, the head and the end.
  func readToEnd(
    _ id: UUID, by peer: String = Fleet.laptop
  ) async throws -> (bytes: Data, upstream: UpstreamHead?, end: ModelRequestEnd) {
    var (bytes, upstream) = (Data(), UpstreamHead?.none)
    for _ in 0..<40 {
      let read = try await requests.read(
        ModelRequests.text(of: id), from: Int64(bytes.count), waiting: 2, by: peer
      )
      .get()
      bytes += read.bytes
      upstream = read.upstream ?? upstream
      if let end = read.end { return (bytes, upstream, end) }
    }
    throw NotEnded()
  }

  /// The row of `peer`'s request `id`.
  func row(_ id: UUID, by peer: String = Fleet.laptop) throws -> ModelRequestRow? {
    try ModelRequestRows.row(signer: peer, uniqueID: id, in: database)
  }

  /// The state the row of `peer`'s request `id` reaches once it leaves `running`, waited for.
  func ended(_ id: UUID, by peer: String = Fleet.laptop) async throws -> String? {
    for _ in 0..<500 {
      if let state = try row(id, by: peer)?.state, state != ModelRequestRows.running { return state }
      try await Task.sleep(for: .milliseconds(5))
    }
    return try row(id, by: peer)?.state
  }

  /// How many requests have a row, and how many replay records are held for them: those of the objects the gateway
  /// was started with left out.
  var recorded: [Int64] {
    get throws {
      let held = try replayRecords(in: database)
      return [
        try database.withConnection {
          try $0.row("SELECT count(*) FROM model_requests") { try $0.integer(0) }
        } ?? 0, held - replaysAtStart,
      ]
    }
  }
}

struct NotEnded: Error {}

/// A reply the provider sends: a status, the four headers kept and one more, and two chunks.
let completedReply = FakeTransport.Script.reply(
  status: 200,
  headers: ["content-type": "text/event-stream", "request-id": "req-1", "x-other": "dropped"],
  chunks: [Data("event: one\n\n".utf8), Data("event: two\n\n".utf8)])

/// The provider request reaches the provider exactly as the start carried it, and its reply is read to its end: every
/// byte as it came, the status and the headers kept. The row records the end, and the start and end are logged.
@Test(.timeLimit(.minutes(1))) func aStartIsSentAsReceivedAndItsReplyIsReadToTheEnd() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: FakeTransport([completedReply]))
  let id = try gateway.start(try scene.start()).get()
  let reply = try await gateway.readToEnd(id)
  #expect(reply.bytes == Data("event: one\n\nevent: two\n\n".utf8))
  #expect(
    reply.upstream
      == UpstreamHead(status: 200, headers: ["content-type": "text/event-stream", "request-id": "req-1"]))
  #expect(reply.end == .completed)
  #expect(gateway.transport.requests.map(\.httpBody) == [opusRequest])
  #expect(gateway.transport.requests.first?.value(forHTTPHeaderField: "anthropic-version") == allowedVersion)
  #expect(try await gateway.ended(id) == "completed")
  #expect(
    scene.log.entries("model_request_started").map { $0.metadata["request_id"]?.description } == [
      ModelRequests.text(of: id)
    ])
  #expect(scene.log.entries("model_request_ended").map { $0.metadata["end"]?.description } == ["completed"])
}

/// Every end the provider's side can give is reached, and recorded in the row: `credential_refused` with no head and
/// no byte.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (FakeTransport.Script.unreachable, "upstream_unreachable", false),
    (
      .reply(status: 200, headers: [:], chunks: [Data("a".utf8)], error: URLError(.networkConnectionLost)),
      "upstream_cut", true
    ),
    (.reply(status: 401, headers: [:], chunks: [Data("no".utf8)]), "credential_refused", false),
    (.reply(status: 200, headers: [:], chunks: [Data(count: (1 << 20) + 1)]), "reply_too_large", true),
    (.reply(status: 529, headers: ["retry-after": "3"], chunks: [Data("busy".utf8)]), "completed", true),
  ])
func everyEndOfTheProvidersSideIsReached(script: FakeTransport.Script, end: String, head: Bool) async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelReplyMaxBytes = 1 << 20
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([script]))
  let id = try gateway.start(try scene.start()).get()
  let reply = try await gateway.readToEnd(id)
  #expect(reply.end.rawValue == end)
  #expect((reply.upstream != nil) == head)
  if end == "credential_refused" { #expect(reply.bytes.isEmpty) }
  #expect(try await gateway.ended(id) == end)
}

/// A request the provider holds open until it is stopped: a transport whose gate is never opened. A test that leaves
/// one running stops it as it ends.
private func holding(_ gate: Gate = Gate()) -> FakeTransport { FakeTransport([], gate: gate) }

/// A cancel stops the provider request and ends the request `canceled`; it is answered the same when sent again. A
/// reply read to its end gives the same again when read again; a cancel of a request that ended keeps its end, and
/// lets go of its reply, so a read gives the end and the length alone.
@Test(.timeLimit(.minutes(1))) func aCancelStopsTheRequestAndIsAnsweredTheSameAgain() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  #expect(throws: Never.self) { try gateway.requests.cancel(text, by: Fleet.laptop).get() }
  #expect(throws: Never.self) { try gateway.requests.cancel(text, by: Fleet.laptop).get() }
  #expect(try await gateway.readToEnd(id).end == .canceled)
  #expect(try await gateway.ended(id) == "canceled")

  let done = try scene.gateway(on: gateway.database, transport: FakeTransport([completedReply]))
  let other = try done.start(try scene.start()).get()
  let text2 = ModelRequests.text(of: other)
  let reply = try await done.readToEnd(other)
  #expect(reply.end == .completed)
  #expect(try await done.ended(other) == "completed")
  #expect(try await done.readToEnd(other) == reply)
  #expect(throws: Never.self) { try done.requests.cancel(text2, by: Fleet.laptop).get() }
  #expect(try done.row(other)?.state == "completed")
  #expect(
    try await done.requests.read(text2, from: 0, waiting: 0, by: Fleet.laptop).get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .completed, length: 24))
  // Once its log is let go, a cancel changes nothing either: the row keeps its end.
  scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyRetentionSeconds))
  done.requests.sweep()
  #expect(throws: Never.self) { try done.requests.cancel(text2, by: Fleet.laptop).get() }
  #expect(try done.row(other)?.state == "completed")
  #expect(
    try await done.requests.read(text2, from: 0, waiting: 0, by: Fleet.laptop).get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .completed, length: 24))
  #expect(
    scene.log.entries("model_request_ended").filter { $0.metadata["request_id"]?.description == text2 }.map {
      $0.metadata["end"]?.description
    } == ["completed"])
}

/// A cancel of another identity's request is `not_found`, answered in the session exactly as the cancel of an id no
/// request has, and leaves the request running.
@Test(.timeLimit(.minutes(1))) func aCancelOfAnotherIdentitysRequestIsAnsweredAsAMissingOne() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let laptops = try gateway.start(try scene.start()).get()
  let phone = try scene.device(Fleet.phone, carrier: InProcessGatewayCarrier(gateway.sessions))
  func cancel(_ id: UUID) async throws -> SessionResponse {
    try await phone.client.send(
      SessionRequest(method: "POST", path: "/model/requests/\(ModelRequests.text(of: id))/cancel"))
  }
  let others = try await cancel(laptops)
  let missing = try await cancel(UUID())
  #expect(others.status == 404)
  #expect(try JSONDecoder().decode(Components.Schemas.Problem.self, from: others.body).reason == "not_found")
  #expect(others == missing)
  #expect(try gateway.row(laptops)?.state == "running")
}

/// A cancel once the peer's grant was revoked is refused for the grant, whether the request's log is held or let go,
/// and changes nothing: the request ended `grant_ended` as the roster was adopted, and keeps that end.
@Test(.timeLimit(.minutes(1))) func aCancelAfterTheGrantWasRevokedIsRefused() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  let revoked = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
    }
  }
  try adopt(revoked, on: gateway, scene: scene)
  #expect(try await gateway.ended(id) == "grant_ended")
  #expect(throws: GatewayProblem.denied(.permissionNotGranted)) {
    try gateway.requests.cancel(text, by: Fleet.laptop).get()
  }
  scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyRetentionSeconds))
  gateway.requests.sweep()
  #expect(throws: GatewayProblem.denied(.permissionNotGranted)) {
    try gateway.requests.cancel(text, by: Fleet.laptop).get()
  }
  #expect(try gateway.row(id)?.state == "grant_ended")
}

/// A running request no one reads for the abandon time is abandoned: its provider request stopped, its end
/// `abandoned`, its log let go, so it no longer counts against capacity. One read meanwhile keeps it.
@Test(.timeLimit(.minutes(1))) func aRequestNoOneReadsIsAbandoned() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  scene.clock.advance(by: 29)
  gateway.requests.sweep()
  _ = try await gateway.requests.read(ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop).get()
  scene.clock.advance(by: 29)
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "running")
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))
  scene.clock.advance(by: 1)
  gateway.requests.sweep()
  #expect(try await gateway.ended(id) == "abandoned")
  let read = try await gateway.requests.read(
    ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop
  ).get()
  #expect(read == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .abandoned, length: 0))
  #expect(throws: Never.self) { try gateway.start(try scene.start()).get() }
}

/// A reply read from its start more often than the abandon time, never to its end, holds its place only for the
/// retention after it ended: then its log is let go, and a start is taken in its place. A read then gives the end
/// and the reply's length alone, so the client sees what it lost.
@Test(.timeLimit(.minutes(1))) func aReplyReadButNeverToItsEndIsLetGoTheRetentionAfterItEnded() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let big = FakeTransport.Script.reply(status: 200, headers: [:], chunks: [Data(count: 300 << 10)])
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([big, completedReply]))
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  #expect(try await gateway.ended(id) == "completed")
  for advance in [29, 29, 29, 29, 3] {
    scene.clock.advance(by: TimeInterval(advance))
    gateway.requests.sweep()
    let read = try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
    #expect(read.end == nil)
    #expect(read.bytes.count == ModelRequests.readMaximum)
  }
  #expect(gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)) == .failure(.overCapacity))
  scene.clock.advance(by: 1)
  gateway.requests.sweep()
  #expect(
    try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .completed, length: 300 << 10))
  #expect(throws: Never.self) { try gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)).get() }
}

/// A roster that ends the peer's `model.invoke` grant for a request's route ends its running requests, `grant_ended`,
/// and leaves the requests of others; a read of it, and a repeat of its start, are then refused for the grant.
@Test(.timeLimit(.minutes(1))) func anAdoptionThatEndsAGrantEndsThePeersRequests() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let laptopsStart = try scene.start()
  let laptops = try gateway.start(laptopsStart).get()
  let phones = try gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).get()
  let narrowed = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(GatewayScene.binding("model-user", routes: ["local-*"]))
    }
  }
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [narrowed.encoded], rosterVersion: narrowed.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: narrowed)))
  #expect(try await gateway.ended(laptops) == "grant_ended")
  #expect(try gateway.row(phones, by: Fleet.phone)?.state == "running")
  let read = await gateway.requests.read(
    ModelRequests.text(of: laptops), from: 0, waiting: 0, by: Fleet.laptop)
  #expect(read == .failure(.denied(.outOfScope)))
  // A repeat is answered only while the grant holds.
  #expect(gateway.start(laptopsStart) == .failure(.denied(.outOfScope)))
}

/// A binding that expires ends the requests it allowed at the next sweep, as an adoption would.
@Test(.timeLimit(.minutes(1))) func aBindingThatExpiresEndsItsRequestsAtTheSweep() async throws {
  let scene = try GatewayScene()
  let expiring = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(
        GatewayScene.binding("model-user", expires: Fleet.start + 10))
    }
  }
  let chain = [scene.fleet.roster, scene.roster, expiring]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), transport: holding())
  let id = try gateway.start(try scene.start(roster: expiring)).get()
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "running")
  scene.clock.advance(by: 11)
  gateway.requests.sweep()
  #expect(try await gateway.ended(id) == "grant_ended")
}

/// An adoption that ends the gateway's own standing ends every request `shutdown`, logged `standing_ended`, and no start
/// is taken until it serves again; a stop ends them `shutdown` too, logged `stopped`.
@Test(.timeLimit(.minutes(1))) func losingTheStandingOrStoppingEndsEveryRequest() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  let laptops = try gateway.start(try scene.start()).get()
  let phones = try gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).get()
  let suspended = try scene.changingGateway(of: scene.roster) { $0.status = .suspended }
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [suspended.encoded], rosterVersion: suspended.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: suspended)))
  #expect(try await gateway.ended(laptops) == "shutdown")
  #expect(try await gateway.ended(phones, by: Fleet.phone) == "shutdown")
  #expect(
    scene.log.entries("model_requests_ended").map { $0.metadata["reason"]?.description } == ["standing_ended"]
  )
  #expect(gateway.start(try scene.start(roster: suspended)) == .failure(.sessionUnavailable))

  let active = try scene.changingGateway(of: suspended) { $0.status = .active }
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [active.encoded], rosterVersion: active.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: active)))
  gateway.sessions.sweep()
  let later = try gateway.start(try scene.start(roster: active)).get()
  gateway.requests.endAll(because: .stopped)
  #expect(try await gateway.ended(later) == "shutdown")
  #expect(
    scene.log.entries("model_requests_ended").map { $0.metadata["reason"]?.description } == [
      "standing_ended", "stopped",
    ])
  #expect(gateway.start(try scene.start(roster: active)) == .failure(.sessionUnavailable))
}

/// A restart ends every request its last run left running as `shutdown`. A repeat of one is answered its id, and never
/// started again; a read of it gives its end alone, since its log went with the run.
@Test(.timeLimit(.minutes(1))) func aRestartEndsRunningRequestsAndARepeatReadsItsEnd() async throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let start = try scene.start()
  let gate = Gate()
  let id = try scene.gateway(on: database, transport: holding(gate)).start(start).get()
  // The run before is let go of as it would be by a stop that wrote nothing: its request ends unreachable, unrecorded.
  defer { gate.open() }
  let restarted = try scene.gateway(on: database, transport: FakeTransport([completedReply]))
  #expect(try restarted.row(id)?.state == "shutdown")
  #expect(scene.log.entries("model_requests_ended").map { $0.metadata["reason"]?.description } == ["stopped"])
  #expect(restarted.start(start) == .success(id))
  let read = try await restarted.requests.read(
    ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop
  )
  .get()
  // No length was recorded, so none is given: the client takes the reply as cut.
  #expect(read == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .shutdown, length: nil))
  #expect(restarted.transport.requests.isEmpty)
}

/// An exact repeat is answered the first copy's id and never started twice, also at capacity; a copy of the same
/// unique id with other content is `replayed`; one sent in another peer's session is `signer_not_peer`.
@Test(.timeLimit(.minutes(1))) func aRepeatIsAnsweredItsIdAndNeverStartedTwice() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let uniqueID = SignedObjectHeader.newUniqueID()
  let start = try scene.start(uniqueID: uniqueID)
  let id = try gateway.start(start).get()
  #expect(id == uniqueID)
  #expect(gateway.start(start) == .success(id))
  #expect(
    gateway.start(try scene.start(maxCost: 9_999_999, uniqueID: uniqueID))
      == .failure(.modelRequest(.object(.replayed))))
  #expect(gateway.start(start, by: Fleet.phone) == .failure(.modelRequest(.signerNotPeer)))
  try await Task.sleep(for: .milliseconds(20))
  #expect(gateway.transport.requests.count == 1)
  #expect(try gateway.recorded == [1, 1])
}

/// A node and a console sign a request that verifies, and are denied at the grant, which neither may hold; a tablet
/// whose grant covers no route is denied for scope. Nothing is recorded, and nothing sent.
@Test(.timeLimit(.minutes(1))) func aNodeAConsoleOrAnUncoveredRouteIsDenied() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  #expect(
    gateway.start(try scene.start(by: Fleet.mac), by: Fleet.mac) == .failure(.denied(.permissionNotGranted)))
  #expect(
    gateway.start(try scene.start(by: Fleet.console), by: Fleet.console)
      == .failure(.denied(.permissionNotGranted)))
  #expect(
    gateway.start(try scene.start(by: GatewayScene.tablet, key: scene.tabletKey), by: GatewayScene.tablet)
      == .failure(.denied(.outOfScope)))
  #expect(
    gateway.start(try scene.start(by: Fleet.phone, route: "claude-haiku"), by: Fleet.phone)
      == .failure(.denied(.outOfScope)))
  #expect(try gateway.recorded == [0, 0])
  #expect(gateway.transport.requests.isEmpty)
  #expect(
    gateway.metrics.series(MetricCatalog.authzDecisionsTotal) == [
      [
        "verifier": "gateway", "permission": "model.invoke", "result": "denied",
        "reason": "permission_not_granted",
      ]: 2,
      ["verifier": "gateway", "permission": "model.invoke", "result": "denied", "reason": "out_of_scope"]: 2,
    ])
}

/// Two requests for each identity and eight in all by default; past either, a start is 409 `over_capacity`, counted
/// with no identity, and records nothing, so the same start is taken once there is room. A cancel makes room at once.
@Test(.timeLimit(.minutes(1))) func overCapacityIsRefusedAndRecordsNothing() async throws {
  #expect(GatewaySettings().modelStreamsPerIdentity == 2)
  #expect(GatewaySettings().modelStreamsTotal == 8)
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsTotal = 3
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let first = try gateway.start(try scene.start()).get()
  _ = try gateway.start(try scene.start()).get()
  let third = try scene.start()
  #expect(gateway.start(third) == .failure(.overCapacity))
  _ = try gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).get()
  #expect(gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone) == .failure(.overCapacity))
  #expect(try gateway.recorded == [3, 3])
  #expect(gateway.metrics.series(MetricCatalog.modelRefusalsTotal) == [["reason": "over_capacity"]: 2])
  #expect(GatewayProblem.overCapacity.status == 409)

  _ = try gateway.requests.cancel(ModelRequests.text(of: first), by: Fleet.laptop).get()
  #expect(throws: Never.self) { try gateway.start(third).get() }
  #expect(
    try await gateway.requests.read(ModelRequests.text(of: first), from: 0, waiting: 0, by: Fleet.laptop)
      .get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .canceled, length: 0))
}

/// The checks come in the spec's order: verification before the grant, the grant before the provider request, the
/// provider request before capacity, so a start that can never pass is refused for its body whatever the capacity,
/// and capacity before the reservation.
@Test(.timeLimit(.minutes(1))) func theChecksComeInTheSpecsOrder() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  (settings.modelStreamsPerIdentity, settings.modelStreamsTotal) = (1, 1)
  let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let broken = Data(#"{"model":"model-large"}"#.utf8)
  #expect(
    gateway.start(try scene.start(provider: broken, maxCost: 0))
      == .failure(.invalidBody(detail: "stream_required")))
  _ = try gateway.start(try scene.start()).get()
  #expect(
    gateway.start(try scene.start(provider: broken)) == .failure(.invalidBody(detail: "stream_required")))
  #expect(
    gateway.start(try scene.start(route: "unserved")) == .failure(.invalidBody(detail: "unknown_route")))
  #expect(gateway.start(try scene.start(maxCost: 0)) == .failure(.overCapacity))
  #expect(
    gateway.start(try scene.start(by: Fleet.phone, route: "claude-haiku", provider: broken), by: Fleet.phone)
      == .failure(.denied(.outOfScope)))
  #expect(
    gateway.start(try scene.start(by: Fleet.mac), by: Fleet.mac) == .failure(.denied(.permissionNotGranted)))
  #expect(
    gateway.start(try scene.start(by: Fleet.mac, audience: "other"), by: Fleet.mac)
      == .failure(.modelRequest(.object(.wrongAudience))))
  #expect(try gateway.recorded == [1, 1])
}

/// The reservation is the route's output cap at the dearest output price and the request's bytes, halved, at the
/// dearest input price, of the route's prices and its fallback models': over `max_cost` is 409 `max_cost_exceeded`
/// with the reservation, and records nothing; exactly `max_cost` passes.
@Test(.timeLimit(.minutes(1))) func aReservationOverMaxCostIsRefusedAndExactlyItPasses() async throws {
  let route = try #require(try GatewayScene.routes.routes.first)
  let reservation = ModelRequests.reservation(forBodyOf: opusRequest.count, on: route)
  let tokens = UInt64((opusRequest.count + 1) / 2)
  #expect(reservation == (tokens * 3_750_000 + 32_000 * 15_000_000 + 999_999) / 1_000_000)
  let fallback = ModelRoute(
    name: "f", dialect: .anthropicMessages, model: "m", maxTokens: 10,
    prices: ModelPrices(input: 1_000_000, output: 2_000_000, cacheWrite: 0, cacheRead: 0), versions: ["v"],
    betas: [], fallbacks: true,
    fallbackPrices: ["n": ModelPrices(input: 0, output: 5_000_000, cacheWrite: 7_000_000, cacheRead: 0)])
  #expect(ModelRequests.reservation(forBodyOf: 3, on: fallback) == 2 * 7 + 10 * 5)

  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let over = try scene.start(maxCost: Int64(reservation) - 1)
  #expect(gateway.start(over) == .failure(.modelRequest(.maxCostExceeded(reservation: reservation))))
  #expect(
    GatewayProblem.modelRequest(.maxCostExceeded(reservation: reservation)).reservation == Int64(reservation))
  #expect(try gateway.recorded == [0, 0])
  #expect(throws: Never.self) { try gateway.start(try scene.start(maxCost: Int64(reservation))).get() }
}

/// The provider request is checked on its route, with the version and betas the start names: a route the gateway does
/// not serve, a version or beta the route does not allow, and a body it does not take are `invalid_body`.
@Test(.timeLimit(.minutes(1))) func theProviderRequestIsCheckedOnItsRoute() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  #expect(
    gateway.start(try scene.start(route: "unserved")) == .failure(.invalidBody(detail: "unknown_route")))
  #expect(
    gateway.requests.start(try scene.start(), version: "2099-01-01", betas: [], by: Fleet.laptop)
      == .failure(.invalidBody(detail: "version_not_allowed")))
  #expect(
    gateway.start(try scene.start(), betas: ["beta-x"]) == .failure(.invalidBody(detail: "beta_not_allowed")))
  #expect(try gateway.recorded == [0, 0])
}

/// A start holds the roster to the bound for secret-bearing work, 900 s, through its last second; the listing, reads
/// and cancels hold it to the bound for other work.
@Test(.timeLimit(.minutes(1))) func aStartNeedsTheSecretBearingBoundAndAReadDoesNot() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  scene.clock.advance(by: 900)
  let last = try gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)).get()
  _ = try gateway.requests.cancel(ModelRequests.text(of: last), by: Fleet.laptop).get()
  scene.clock.advance(by: 1)
  #expect(gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)) == .failure(.rosterStale))
  #expect(throws: Never.self) {
    try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
  }
  #expect(try await gateway.readToEnd(id).end == .canceled)
}

/// A read of an id that is not one of the peer's requests is `not_found`: an unknown id, another identity's, and one
/// not in the form a start gives.
@Test(.timeLimit(.minutes(1))) func aReadOfAnotherIdentitysRequestIsNotFound() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  for (id, peer) in [
    (text, Fleet.phone), (ModelRequests.text(of: UUID()), Fleet.laptop), (text.uppercased(), Fleet.laptop),
    ("x", Fleet.laptop),
  ] {
    #expect(await gateway.requests.read(id, from: 0, waiting: 0, by: peer) == .failure(.notFound))
    #expect(throws: GatewayProblem.notFound) { try gateway.requests.cancel(id, by: peer).get() }
  }
  #expect(try gateway.row(id)?.state == "running")
}

/// A read answers no sooner than 250 ms after the last answer for the request, held until then, and an empty one
/// waits as asked; a wait over 25 s and an offset past the bytes held are `invalid_query`.
@Test(.timeLimit(.minutes(1))) func readsAreSpacedAndWaitAsAsked() async throws {
  let scene = try GatewayScene()
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply], gate: gate))
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  let clock = ContinuousClock()
  let started = clock.now
  let first = try await gateway.requests.read(text, from: 0, waiting: 1, by: Fleet.laptop).get()
  let waited = clock.now - started
  #expect(first == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: nil, length: nil))
  #expect(waited >= .seconds(1))
  gate.open()
  let again = clock.now
  #expect(
    try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get().bytes.isEmpty == false)
  // Measured from just after the last answer, so a little under the spacing.
  #expect(clock.now - again >= ModelRequests.readSpacing - .milliseconds(10))
  #expect(try await gateway.readToEnd(id).end == .completed)
  #expect(
    await gateway.requests.read(text, from: 0, waiting: 26, by: Fleet.laptop)
      == .failure(.invalidQuery(detail: "wait must be from 0 to 25")))
  #expect(
    await gateway.requests.read(text, from: 25, waiting: 0, by: Fleet.laptop)
      == .failure(.invalidQuery(detail: "offset past the reply")))
}

/// Reads of one request in flight together answer in turn, 250 ms apart: two that wait for the same bytes both give
/// them, one turn after the other. Of two that come at once for a reply at its end, the one whose turn does not come
/// by the later of its wait and 250 ms after the answer before it came answers nothing, rather than wait on the other.
@Test(.timeLimit(.minutes(1))) func readsInFlightTogetherAreSpacedAllTheSame() async throws {
  let scene = try GatewayScene()
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply], gate: gate))
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  let clock = ContinuousClock()
  func together(
    waiting wait: Int64, opening: Bool
  ) async throws -> [(at: ContinuousClock.Instant, read: ModelReplyRead)] {
    async let first = {
      let read = try await gateway.requests.read(text, from: 0, waiting: wait, by: Fleet.laptop).get()
      return (clock.now, read)
    }()
    async let second = {
      let read = try await gateway.requests.read(text, from: 0, waiting: wait, by: Fleet.laptop).get()
      return (clock.now, read)
    }()
    if opening {
      try? await Task.sleep(for: .milliseconds(100))
      gate.open()
    }
    return try await [first, second].sorted { $0.0 < $1.0 }.map { (at: $0.0, read: $0.1) }
  }
  // Measured as each read returns, which a loaded machine may delay a little after the gateway answered it.
  let spaced = ModelRequests.readSpacing - .milliseconds(50)
  // Both wait for the reply's first bytes, which come at once.
  let waiting = try await together(waiting: 5, opening: true)
  #expect(waiting.allSatisfy { !$0.read.bytes.isEmpty })
  #expect(waiting[1].at - waiting[0].at >= spaced)
  #expect(try await gateway.readToEnd(id).end == .completed)
  // Both come at once for the reply at its end: one has its turn and gives it, the other answers nothing.
  let reads = try await together(waiting: 0, opening: false).map(\.read)
  #expect(reads.count { $0.end == .completed && $0.length == 24 } == 1)
  #expect(
    reads.count { $0 == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: nil, length: nil) } == 1)
}

/// A request a presence signature started keeps that credit: a grant that needs presence lets it start, and its
/// repeat, and its reads and cancel go on in the session, which carries none; a start without the signature is
/// refused for it.
@Test(.timeLimit(.minutes(1))) func aPresenceSignedStartKeepsItsCredit() async throws {
  let scene = try GatewayScene()
  let present = try scene.fleet.successor(of: scene.roster) { document in
    document.roles.append(
      RosterRole(
        name: "model-user-present", builtin: false,
        grants: [Grant(permission: "model.invoke", scope: GrantScope(), condition: .device)]))
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings.append(GatewayScene.binding("model-user-present"))
    }
  }
  let chain = [scene.fleet.roster, scene.roster, present]
  let gateway = try scene.gateway(on: try scene.enrolled(chain: chain), transport: holding())
  #expect(gateway.start(try scene.start(roster: present)) == .failure(.denied(.presenceRequired)))
  let start = try scene.start(presence: true, roster: present)
  let id = try gateway.start(start).get()
  // A repeat proves what the first copy proved.
  #expect(gateway.start(start) == .success(id))
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.presence?.keyDigest.count == 32)
  #expect(throws: Never.self) {
    try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
  }
  #expect(try await gateway.readToEnd(id).end == .canceled)
}

/// Adopts `roster` as the coordinator delivers it.
private func adopt(_ roster: VerifiedRoster, on gateway: ComposedGateway, scene: GatewayScene) throws {
  _ = try gateway.roster.receive(
    DeliveredRosters(
      rosters: [roster.encoded], rosterVersion: roster.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: roster)))
}

/// The scene's roster with the laptop's `model.invoke` given by roles of these conditions, bound in this order.
private func laptopGranted(_ conditions: [GrantCondition], in scene: GatewayScene) throws -> VerifiedRoster {
  try scene.fleet.successor(of: scene.roster) { document in
    for (index, condition) in conditions.enumerated() {
      document.roles.append(
        RosterRole(
          name: "model-user-\(index)", builtin: false,
          grants: [Grant(permission: "model.invoke", scope: GrantScope(), condition: condition)]))
    }
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
      document.identities[index].bindings += conditions.indices.map {
        GatewayScene.binding("model-user-\($0)")
      }
    }
  }
}

/// What a roster does to the laptop's presence key.
enum PresenceKeyChange: Sendable {
  /// Lists the same key, as it was.
  case kept
  /// Lists the same key, held in software only.
  case madeSoftwareOnly
  /// Lists none.
  case removed
  /// Lists another key, held in hardware: a rotation.
  case rotated

  /// What a read of a request the laptop's old key started is refused under such a roster; nil when it is allowed.
  var denial: AuthorizationDenial? {
    switch self {
    case .kept: nil
    case .madeSoftwareOnly: .presenceKeyNotHardware
    case .removed, .rotated: .presenceRequired
    }
  }
}

/// The successor of `roster` with the laptop's presence key changed so, and the key it lists for a rotation.
private func changingPresenceKey(
  of roster: VerifiedRoster, in scene: GatewayScene, _ change: PresenceKeyChange
) throws -> (VerifiedRoster, SoftwareCompositeSigningKey?) {
  let rotated = change == .rotated ? try SoftwareCompositeSigningKey() : nil
  let changed = try scene.fleet.successor(of: roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      let key = document.identities[index].presenceKey
      switch change {
      case .kept: break
      case .madeSoftwareOnly:
        document.identities[index].presenceKey = key.map {
          RosterPublicKey(
            publicKey: $0.publicKey, protection: KeyProtection(mldsa: .software, ecdsa: .software))
        }
      case .removed: document.identities[index].presenceKey = nil
      case .rotated:
        document.identities[index].presenceKey = rotated.map {
          RosterPublicKey(
            publicKey: $0.publicKey.rawRepresentation,
            protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware))
        }
      }
    }
  }
  return (changed, rotated)
}

/// A request a presence signature started is evaluated again with that signature under each roster, which checks the
/// laptop's presence key afresh, and the signature counts only for the key that made it: one that makes the key
/// software only ends it `grant_ended`, and refuses its read and cancel `presence_key_not_hardware`, as it refuses a
/// new start; one that removes the key, or rotates it to another hardware key, refuses them `presence_required`, while
/// a new start signed with the rotated key is allowed. Its row, once the run that held its log is gone, is evaluated
/// the same way.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [PresenceKeyChange.madeSoftwareOnly, .removed, .rotated])
func aPresenceCreditIsCheckedAgainstThePresenceKeyHeldNow(change: PresenceKeyChange) async throws {
  let denial = try #require(change.denial)
  let scene = try GatewayScene()
  let present = try laptopGranted([.device], in: scene)
  let database = try scene.enrolled(chain: [scene.fleet.roster, scene.roster, present])
  let gateway = try scene.gateway(on: database, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start(presence: true, roster: present)).get()
  let text = ModelRequests.text(of: id)
  let (changed, rotated) = try changingPresenceKey(of: present, in: scene, change)
  try adopt(changed, on: gateway, scene: scene)
  #expect(try await gateway.ended(id) == "grant_ended")
  switch change {
  case .madeSoftwareOnly:
    #expect(gateway.start(try scene.start(presence: true, roster: changed)) == .failure(.denied(denial)))
  case .rotated:
    let next = try gateway.start(try scene.start(presence: true, presenceKey: rotated, roster: changed)).get()
    gateway.requests.sweep()
    #expect(try gateway.row(next)?.state == "running")
    #expect(try gateway.row(next)?.presence?.keyDigest.count == 32)
    #expect(try gateway.row(next)?.presence != gateway.row(id)?.presence)
  case .kept, .removed: break
  }
  #expect(
    await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop) == .failure(.denied(denial)))
  #expect(throws: GatewayProblem.denied(denial)) { try gateway.requests.cancel(text, by: Fleet.laptop).get() }
  let restarted = try scene.gateway(on: database, transport: holding())
  #expect(
    await restarted.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop) == .failure(.denied(denial)))
}

/// A request a presence signature started keeps that credit under a later roster that lists the same presence key,
/// held in hardware still: each sweep and that roster's adoption end nothing, and its read and cancel are allowed. Its
/// row, once the run that held its log is gone, is allowed the same way.
@Test(.timeLimit(.minutes(1))) func aPresenceCreditOutlivesARosterThatKeepsItsKey() async throws {
  let scene = try GatewayScene()
  let present = try laptopGranted([.device], in: scene)
  let (kept, _) = try changingPresenceKey(of: present, in: scene, .kept)
  let database = try scene.enrolled(chain: [scene.fleet.roster, scene.roster, present])
  let gateway = try scene.gateway(on: database, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start(presence: true, roster: present)).get()
  let text = ModelRequests.text(of: id)
  try adopt(kept, on: gateway, scene: scene)
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "running")
  _ = try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
  #expect(throws: Never.self) { try gateway.requests.cancel(text, by: Fleet.laptop).get() }
  #expect(try await gateway.ended(id) == "canceled")
  let restarted = try scene.gateway(on: database, transport: holding())
  #expect(
    try await restarted.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .canceled, length: 0))
}

/// A presence-signed request is allowed by any grant that covers its route and whose condition it meets, whatever the
/// order of the grants: one that needs a vault approval, listed before or after one that needs presence, ends nothing.
/// Its row, once the run that held its log is gone, is allowed the same way.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [[GrantCondition.vault, .device], [.device, .vault]])
func aPresenceCreditDoesNotDependOnTheOrderOfTheGrants(conditions: [GrantCondition]) async throws {
  let scene = try GatewayScene()
  let mixed = try laptopGranted(conditions, in: scene)
  let database = try scene.enrolled(chain: [scene.fleet.roster, scene.roster, mixed])
  let gateway = try scene.gateway(on: database, transport: holding())
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start(presence: true, roster: mixed)).get()
  let text = ModelRequests.text(of: id)
  _ = try await gateway.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "running")
  #expect(throws: Never.self) { try gateway.requests.cancel(text, by: Fleet.laptop).get() }
  #expect(try await gateway.ended(id) == "canceled")
  let restarted = try scene.gateway(on: database, transport: holding())
  #expect(
    try await restarted.requests.read(text, from: 0, waiting: 0, by: Fleet.laptop).get()
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: .canceled, length: 0))
}

/// A start, a read and a cancel through a device's own session, by the generated client: 202 with the id, the bytes
/// as base64 with the head and the end, then 204; a refusal is the `Problem`, with `reservation` for
/// `max_cost_exceeded`.
@Test(.timeLimit(.minutes(1))) func theOperationsAreAnsweredInADevicesSession() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: FakeTransport([completedReply]))
  let laptop = try scene.device(Fleet.laptop, carrier: InProcessGatewayCarrier(gateway.sessions))
  let started = try await laptop.api.startModelRequest(
    query: .init(version: allowedVersion),
    body: .application_vnd_period_cerebryte_period_model_hyphen_start(HTTPBody(try scene.start())))
  let id = try started.accepted.body.json.request_id
  var bytes = Data()
  var stream: Components.Schemas.ModelStream?
  for _ in 0..<20 {
    let read = try await laptop.api.readModelStream(
      path: .init(request_id: id), query: .init(offset: Int64(bytes.count), wait: 2))
    let answered = try read.ok.body.json
    bytes += Data(answered.bytes.data)
    stream = answered
    if answered.end != nil { break }
  }
  #expect(bytes == Data("event: one\n\nevent: two\n\n".utf8))
  #expect(stream?.end?.state == "completed")
  #expect(stream?.end?.length == 24)
  #expect(stream?.upstream?.status == 200)
  #expect(try await laptop.api.cancelModelRequest(path: .init(request_id: id)) == .noContent(.init()))
  let unknown = try await laptop.api.cancelModelRequest(
    path: .init(request_id: ModelRequests.text(of: UUID())))
  guard case .default(let status, let problem) = unknown else { throw NotEnded() }
  #expect(status == 404)
  #expect(try problem.body.json.reason == "not_found")

  let over = try await laptop.api.startModelRequest(
    query: .init(version: allowedVersion),
    body: .application_vnd_period_cerebryte_period_model_hyphen_start(HTTPBody(try scene.start(maxCost: 1))))
  guard case .default(let overStatus, let overProblem) = over else { throw NotEnded() }
  #expect(overStatus == 409)
  #expect(try overProblem.body.json.reason == "max_cost_exceeded")
  let route = try #require(try GatewayScene.routes.routes.first)
  #expect(
    try overProblem.body.json.reservation.map(UInt64.init)
      == ModelRequests.reservation(forBodyOf: opusRequest.count, on: route))
  #expect(
    scene.log.entries("session_read").map { $0.metadata["operation"]?.description }.prefix(1) == [
      "startModelRequest"
    ])
}

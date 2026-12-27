import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteClient
@testable import CerebryteSessionClient

// The session client against a responder made from the session library: it catches up its roster, checks the
// responder hint against it, shakes hands, carries the generated client's calls one at a time, opens one new session
// when the old one is gone, closes at exit, and closes when the roster moves under the coordinator.

/// A client and the coordinator it reaches. The coordinator holds `coordinatorRoster` and publishes it with its
/// checkpoint; without one it holds version 2, which the client holds too, fresh.
private struct Connected {
  let scene: ClientFleet
  let coordinator: SessionCoordinator
  let roster: ClientRoster
  let client: SessionClient
  /// The client's monotonic clock, which times each handshake and the age of a session kept past the bound.
  let monotonic = ManualSleepClock()
  let log = CapturedLog()

  /// - Parameters:
  ///   - coordinatorClockAhead: how far the coordinator's clock is ahead of the client's, in seconds.
  ///   - acceptTakes: how long each accept takes to come back, by the client's monotonic clock.
  ///   - onSessionOpened: the hook the client hands each session it opens.
  ///   - resends: whether the client sends a request again in a new session itself.
  ///   - onSessionEnded: the hook the client hands why each session ended.
  ///   - staleRosterSessionMaximumAge: how long after it opened the open session is kept while the roster stays
  ///     past the bound; nil for the client's default, which the command-line client takes: it is not kept.
  ///   - maximumAgeSeconds: what the coordinator's accepts state as the session's maximum age; nil for none, as a
  ///     coordinator of an older release.
  ///   - reopenMargin: the client's reopen margin; nil for the client's default, which the command-line client takes.
  ///   - reopenLead: the client's reopen lead, given only with `reopenMargin`, as a worker gives both.
  ///   - closeRetries: how many times the client sends a `close` again before a hello when no answer comes back.
  ///   - responder: whom the client opens its sessions to; the coordinator answers as the gateway for the model
  ///     service.
  ///   - carrier: what the client reaches the coordinator through, the coordinator itself unless given.
  init(
    scene: ClientFleet? = nil, coordinatorRoster: VerifiedRoster? = nil,
    coordinatorClockAhead: TimeInterval = 0, acceptTakes: Duration = .zero,
    onSessionOpened: (@Sendable (OpenedSession) -> Void)? = nil, resends: Bool = true,
    onSessionEnded: (@Sendable (ClientSessionEnd) -> Void)? = nil,
    staleRosterSessionMaximumAge: Duration? = nil, maximumAgeSeconds: Int64? = nil,
    reopenMargin: Duration? = nil, reopenLead: Duration = .zero,
    closeRetries: Int64 = SessionClient.defaultCloseRetries, responder: SessionResponderChoice = .coordinator,
    carrier: ((SessionCoordinator) -> any SessionCarrier)? = nil
  ) throws {
    let scene = try scene ?? ClientFleet()
    let published = coordinatorRoster ?? scene.roster
    let directory = DirectoryCoordinator(
      rosters: try Self.chain(scene: scene, to: published),
      checkpoint: try scene.fleet.checkpoint(of: published))
    self.scene = scene
    coordinator = SessionCoordinator(
      scene: scene, roster: published, directory: directory, clockAhead: coordinatorClockAhead,
      monotonic: monotonic, acceptTakes: acceptTakes, service: responder.service)
    coordinator.state.withLock { $0.maximumAgeSeconds = maximumAgeSeconds }
    let carrier = carrier?(coordinator) ?? coordinator
    roster = try scene.clientRoster(log: log)
    if coordinatorRoster == nil {
      try roster.receive(
        DeliveredRosters(
          rosters: [], rosterVersion: 2, checkpoint: try scene.fleet.checkpoint(of: scene.roster)))
    }
    let identity = try ClientIdentity.load(stateDirectory: scene.directory.path, database: scene.database)
    client =
      switch (staleRosterSessionMaximumAge, reopenMargin) {
      case (let maximumAge?, let margin?):
        SessionClient(
          identity: identity, roster: roster, carrier: carrier, responder: responder, clock: scene.clock,
          signingClock: scene.clock,
          logger: log.logger, monotonic: monotonic, resends: resends,
          staleRosterSessionMaximumAge: maximumAge, reopenMargin: margin, reopenLead: reopenLead,
          closeRetries: closeRetries, onSessionOpened: onSessionOpened, onSessionEnded: onSessionEnded)
      case (let maximumAge?, nil):
        SessionClient(
          identity: identity, roster: roster, carrier: carrier, responder: responder, clock: scene.clock,
          signingClock: scene.clock,
          logger: log.logger, monotonic: monotonic, resends: resends,
          staleRosterSessionMaximumAge: maximumAge,
          closeRetries: closeRetries, onSessionOpened: onSessionOpened, onSessionEnded: onSessionEnded)
      case (nil, let margin?):
        SessionClient(
          identity: identity, roster: roster, carrier: carrier, responder: responder, clock: scene.clock,
          signingClock: scene.clock,
          logger: log.logger, monotonic: monotonic, resends: resends, reopenMargin: margin,
          reopenLead: reopenLead,
          closeRetries: closeRetries, onSessionOpened: onSessionOpened, onSessionEnded: onSessionEnded)
      case (nil, nil):
        SessionClient(
          identity: identity, roster: roster, carrier: carrier, responder: responder, clock: scene.clock,
          signingClock: scene.clock,
          logger: log.logger, monotonic: monotonic, resends: resends, closeRetries: closeRetries,
          onSessionOpened: onSessionOpened, onSessionEnded: onSessionEnded)
      }
  }

  /// The generated API client, carried inside the session.
  func api() throws -> Client {
    Client(
      serverURL: try #require(URL(string: "http://127.0.0.1:23732")),
      transport: SessionClientTransport(client: client))
  }

  private static func chain(scene: ClientFleet, to head: VerifiedRoster) throws -> [VerifiedRoster] {
    head.rosterVersion == 2 ? [scene.fleet.roster, scene.roster] : [scene.fleet.roster, scene.roster, head]
  }
}

private let listing = SessionRequest(method: "GET", path: "/jobs")

/// Behind and stale, the client catches up through the directory, checks the hint against the roster it caught up to,
/// shakes hands, and carries a typed call of the generated client; at exit it sends `close`.
@Test(.timeLimit(.minutes(1))) func theClientCatchesUpShakesHandsCarriesATypedCallAndCloses() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.changingCoordinator(of: scene.roster) { $0.labels = ["dispatch"] }
  let connected = try Connected(scene: scene, coordinatorRoster: version3)
  let page = try await connected.api().listJobs(query: .init(state: .queued, limit: 5))
  #expect(try page.ok.body.json.jobs.isEmpty)
  #expect(connected.roster.held.head.rosterVersion == 3)
  #expect(connected.coordinator.directory.directoryRequests.count == 1)
  let hello = try #require(connected.coordinator.hellos.first)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(hello.header.signer == .rosterKey(ClientFleet.client))
  #expect(hello.header.rosterVersion == 3)
  #expect(
    connected.coordinator.requests == [SessionRequest(method: "GET", path: "/jobs?state=queued&limit=5")])
  let opened = try #require(connected.log.entries("session_opened").first)
  #expect(opened.metadata["responder"] == "\(ClientFleet.coordinator)")
  #expect(opened.metadata["roster_version"] == "3")
  #expect(opened.metadata["clock_offset_seconds"] == "0")
  #expect(opened.metadata["clock_offset_bound_seconds"] == "1")

  await connected.client.close()
  #expect(connected.coordinator.closes == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["closed"])
  await #expect(throws: ClientFailure.closed) { try await connected.client.send(listing) }
  await connected.client.close()
  #expect(connected.coordinator.closes == 1)
}

/// The inner response's status, content type and body reach the generated client unchanged.
@Test(.timeLimit(.minutes(1))) func aRefusalInsideTheSessionReachesTheGeneratedClientTyped() async throws {
  let connected = try Connected()
  let job = try await connected.api().getJob(path: .init(jobId: String(repeating: "a", count: 64)))
  guard case .default(let status, let problem) = job else {
    Issue.record("expected a refusal, got \(job)")
    return
  }
  #expect(status == 404)
  #expect(try problem.body.json.reason == "not_found")
  #expect(connected.coordinator.requests.map(\.path) == ["/jobs/\(String(repeating: "a", count: 64))"])
}

/// A request's method, path, content type and body travel unchanged.
@Test(.timeLimit(.minutes(1))) func aRequestWithABodyTravelsUnchanged() async throws {
  let connected = try Connected()
  let object = Data("signed object bytes".utf8)
  let answer = try await connected.api().readDirectory(
    body: .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(object)))
  guard case .default(let status, _) = answer else {
    Issue.record("expected the stub's refusal, got \(answer)")
    return
  }
  #expect(status == 404)
  #expect(
    connected.coordinator.requests == [
      SessionRequest(
        method: "POST", path: "/directory", contentType: "application/vnd.cerebryte.signed-object",
        body: object)
    ])
}

/// The transport refuses, before anything is sent, a body without a content type, which no request message can
/// carry, and a body larger than a frame's plaintext, without reading past that.
@Test(.timeLimit(.minutes(1))) func theTransportRefusesABodyNoFrameCanCarry() async throws {
  let connected = try Connected()
  let transport = SessionClientTransport(client: connected.client)
  let server = try #require(URL(string: "http://127.0.0.1:23732"))
  let untyped = HTTPRequest(method: .post, scheme: nil, authority: nil, path: "/directory")
  await #expect(throws: ClientFailure.frame(.invalidMessage)) {
    _ = try await transport.send(untyped, body: HTTPBody(Data("x".utf8)), baseURL: server, operationID: "x")
  }
  var typed = untyped
  typed.headerFields[.contentType] = "application/vnd.cerebryte.signed-object"
  let oversized = HTTPBody(Data(count: Frame.maximumPlaintextCount + 1))
  await #expect(throws: (any Error).self) {
    _ = try await transport.send(typed, body: oversized, baseURL: server, operationID: "x")
  }
  #expect(connected.coordinator.hints == 0)
  #expect(connected.coordinator.hellos.isEmpty)
}

/// Calls made at once travel one at a time, in one session.
@Test(.timeLimit(.minutes(1))) func callsMadeAtOnceAreCarriedOneAtATime() async throws {
  let connected = try Connected()
  let client = connected.client
  async let first = client.send(listing)
  async let second = client.send(listing)
  async let third = client.send(listing)
  let statuses = try await [first.status, second.status, third.status]
  #expect(statuses == [200, 200, 200])
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.coordinator.requests.count == 3)
}

/// A caller outside the command-line client hears of every session opened, a new one after a restart included, with
/// the coordinator's clock less the client's and how far either way it may be, to warn of it as it chooses
/// (docs/spec/time.md, "Sessions").
@Test(.timeLimit(.minutes(1))) func theHookHearsEverySessionOpenedWithItsClockOffsetAndBound() async throws {
  let heard = Mutex<[OpenedSession]>([])
  let connected = try Connected(
    coordinatorClockAhead: 45, onSessionOpened: { opened in heard.withLock { $0.append(opened) } })
  let opened = try await connected.client.openedSession()
  #expect(opened.responder == ClientFleet.coordinator)
  #expect(opened.clockOffsetSeconds == 45)
  #expect(opened.clockOffsetBoundSeconds == 1)
  #expect(heard.withLock { $0 } == [opened])
  #expect(try await connected.client.send(listing).status == 200)
  #expect(heard.withLock { $0.count } == 1)
  connected.coordinator.restart()
  #expect(try await connected.client.send(listing).status == 200)
  #expect(heard.withLock { $0 } == [opened, opened])
}

/// The client times the handshake on the monotonic clock it is given: an accept 3 s in coming by it widens the bound
/// the hook hears, and a coordinator 1 s ahead shows as 0 within 3 s.
@Test(.timeLimit(.minutes(1))) func theHookHearsTheBoundASlowHandshakeWidens() async throws {
  let heard = Mutex<[OpenedSession]>([])
  let connected = try Connected(
    coordinatorClockAhead: 1, acceptTakes: .seconds(3),
    onSessionOpened: { opened in heard.withLock { $0.append(opened) } })
  let opened = try await connected.client.openedSession()
  #expect(opened.clockOffsetSeconds == 0)
  #expect(opened.clockOffsetBoundSeconds == 3)
  #expect(heard.withLock { $0 } == [opened])
  let logged = try #require(connected.log.entries("session_opened").first)
  #expect(logged.metadata["clock_offset_bound_seconds"] == "3")
}

/// The new session opened after a restart is timed as the first was: each accept 3 s in coming, the hook hears the
/// bound of 3 s twice.
@Test(.timeLimit(.minutes(1))) func theHookHearsTheBoundOfASlowReopenToo() async throws {
  let heard = Mutex<[OpenedSession]>([])
  let connected = try Connected(
    coordinatorClockAhead: 1, acceptTakes: .seconds(3),
    onSessionOpened: { opened in heard.withLock { $0.append(opened) } })
  #expect(try await connected.client.send(listing).status == 200)
  connected.coordinator.restart()
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  let opened = heard.withLock { $0 }
  #expect(opened.map(\.clockOffsetSeconds) == [0, 0])
  #expect(opened.map(\.clockOffsetBoundSeconds) == [3, 3])
}

/// A coordinator that has forgotten the session, as after a restart, answers `session_unknown`: the client opens a new
/// session once and sends the request again.
@Test(.timeLimit(.minutes(1))) func theClientOpensANewSessionOnceWhenTheCoordinatorForgetsIt() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.coordinator.restart()
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.requests.count == 2)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["session_unknown"])
}

/// A response frame that does not open ends the session; the client opens a new one once and sends again.
@Test(.timeLimit(.minutes(1))) func theClientOpensANewSessionOnceAfterAFrameThatDoesNotOpen() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.coordinator.state.withLock { $0.altersNextResponse = true }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.requests.count == 3)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["frame_rejected"])
}

/// A request answered with no frame may have been carried out: the client ends the session and does not send it again;
/// the next call opens a new one.
@Test(.timeLimit(.minutes(1))) func aRequestAnsweredWithNoFrameIsNotSentAgain() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.dropsNextResponse = true }
  await #expect(throws: ClientFailure.outcomeUnknown(.unreachable)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.requests.count == 1)
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["unreachable"])
}

/// Only once: a coordinator that forgets every session is reported as it answers, as an outcome unknown, since the
/// request frame left the client each time.
@Test(.timeLimit(.minutes(1))) func theClientOpensANewSessionOnlyOnce() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.forgetsSessions = true }
  await #expect(
    throws: ClientFailure.outcomeUnknown(.refused(CoordinatorProblem(status: 401, reason: "session_unknown")))
  ) { try await connected.client.send(listing) }
  #expect(connected.coordinator.hellos.count == 2)
}

/// A request that left the client with no authenticated response back is an outcome unknown, whatever the answer
/// said: a relay that drops the response, answers `session_unknown` and then blocks the new handshake leaves the
/// caller knowing only that the request may have run, which it did.
@Test(.timeLimit(.minutes(1))) func aRequestSentWithNoAuthenticatedResponseIsAnOutcomeUnknown() async throws {
  let connected = try Connected()
  #expect(ClientFailure.outcomeUnknown(.unreachable).reason == "outcome_unknown")
  #expect(try await connected.client.send(listing).status == 200)
  connected.coordinator.state.withLock {
    $0.answersNextRequestUnknown = true
    $0.blocksHellos = true
  }
  await #expect(throws: ClientFailure.outcomeUnknown(.unreachable)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.requests.count == 2)
  #expect(connected.coordinator.hellos.count == 1)

  let lost = try Connected()
  lost.coordinator.state.withLock { $0.losesNextAnswer = true }
  await #expect(throws: ClientFailure.outcomeUnknown(.unreachable)) { try await lost.client.send(listing) }
  #expect(lost.coordinator.requests.count == 1)
  #expect(lost.coordinator.hellos.count == 1)
}

/// Nothing sent is no outcome unknown: a coordinator unreachable before any request frame left is `unreachable`.
@Test(.timeLimit(.minutes(1))) func aRequestNeverSentIsUnreachable() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.blocksHellos = true }
  await #expect(throws: ClientFailure.unreachable) { try await connected.client.send(listing) }
  #expect(connected.coordinator.requests.isEmpty)
}

/// Where a carrier fails decides what the caller may think: before the connection was made, nothing was sent, so a new
/// session can safely carry the request again; after, the request may have run.
@Test(.timeLimit(.minutes(1))) func aCarrierThatFailsBeforeConnectingGivesUnreachable() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.refusesConnectionAfterRequests = 0 }
  await #expect(throws: ClientFailure.unreachable) { try await connected.client.send(listing) }
  #expect(ClientFailure.unreachable.reason == "coordinator_unreachable")
  #expect(connected.coordinator.requests.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func aCarrierThatFailsAfterConnectingGivesAnOutcomeUnknown() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.losesNextAnswer = true }
  await #expect(throws: ClientFailure.outcomeUnknown(.unreachable)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.requests.count == 1)
}

/// A request frame that left stays left: when the one sent in the new session is never sent, the first still may have
/// run.
@Test(.timeLimit(.minutes(1))) func aFrameNotSentAfterOneThatLeftIsStillAnOutcomeUnknown() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock {
    $0.answersNextRequestUnknown = true
    $0.refusesConnectionAfterRequests = 1
  }
  await #expect(throws: ClientFailure.outcomeUnknown(.unreachable)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.coordinator.hellos.count == 2)
}

/// The hint names a node its roster does not list as routing: the client refuses it without sending a hello, after
/// asking the directory once whether a newer roster lists it.
@Test(.timeLimit(.minutes(1))) func theClientRefusesAResponderItsRosterDoesNotListAsRouting() async throws {
  for responder in [Fleet.mac, Fleet.laptop, "unknown-1"] {
    let connected = try Connected()
    connected.coordinator.state.withLock { $0.hint = responder }
    await #expect(throws: ClientFailure.responderNotRouting(responder)) {
      try await connected.client.send(listing)
    }
    #expect(connected.coordinator.hellos.isEmpty)
    #expect(connected.coordinator.directory.directoryRequests.count == 1)
    #expect(connected.log.entries("session_refused").first?.metadata["reason"] == "responder_not_routing")
  }
}

/// A coordinator suspended in the client's roster is not routing either.
@Test(.timeLimit(.minutes(1))) func theClientRefusesASuspendedCoordinator() async throws {
  let scene = try ClientFleet()
  let suspended = try scene.changingCoordinator(of: scene.roster) { $0.status = .suspended }
  let connected = try Connected(scene: scene, coordinatorRoster: suspended)
  await #expect(throws: ClientFailure.responderNotRouting(ClientFleet.coordinator)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.hellos.isEmpty)
}

/// A client whose roster is past the bound, and that the directory brings no newer checkpoint, opens no session: it
/// asks for no hint and sends no hello.
@Test(.timeLimit(.minutes(1))) func theClientRefusesAStaleRoster() async throws {
  let connected = try Connected()
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.hints == 0)
  #expect(connected.coordinator.hellos.isEmpty)
  // Its own reason: not the handshake's `roster_stale`, nor the coordinator's.
  #expect(connected.log.entries("session_refused").first?.metadata["reason"] == "client_roster_stale")
}

/// An accept signed under a newer roster than the client's is refused as `roster_stale` by the client's own check:
/// the client catches up and shakes hands again, once.
@Test(.timeLimit(.minutes(1))) func anAcceptUnderANewerRosterMakesTheClientCatchUpAndShakeHandsAgain()
  async throws
{
  let scene = try ClientFleet()
  let version3 = try scene.successor(of: scene.roster) { $0.minimumEngineVersion = "0.0.1" }
  let connected = try Connected(scene: scene)
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.map(\.header.rosterVersion) == [2, 3])
  #expect(connected.roster.held.head.rosterVersion == 3)
}

/// A finish answered `session_unknown`, as when the coordinator restarted between the accept and the finish, makes
/// the client shake hands once more; a second one is reported.
@Test(.timeLimit(.minutes(1))) func aFinishTheCoordinatorForgotIsSentInANewHandshakeOnce() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.pendingToForget = 1 }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)

  let forgetful = try Connected()
  forgetful.coordinator.state.withLock { $0.pendingToForget = 2 }
  await #expect(throws: ClientFailure.refused(CoordinatorProblem(status: 401, reason: "session_unknown"))) {
    try await forgetful.client.send(listing)
  }
  #expect(forgetful.coordinator.hellos.count == 2)
  #expect(forgetful.coordinator.requests.isEmpty)
}

/// A hello the coordinator refuses is reported with its reason, and no session opens.
@Test(.timeLimit(.minutes(1))) func aHelloTheCoordinatorRefusesIsReported() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  connected.coordinator.state.withLock { $0.roster = scene.fleet.roster }
  await #expect(throws: ClientFailure.refused(CoordinatorProblem(status: 401, reason: "roster_stale"))) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.requests.isEmpty)
}

/// When the coordinator's entry in the client's roster changes, the client closes the session before its next call,
/// and opens a new one under the new roster.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheCoordinatorsEntryChanges() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  let version3 = try scene.changingCoordinator(of: scene.roster) { $0.labels = ["dispatch"] }
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.map(\.header.rosterVersion) == [2, 3])
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["roster_entry_changed"])
}

/// When the epoch moves, the client closes the session before its next call, whatever else changed.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheEpochChanges() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  let version3 = try scene.successor(of: scene.roster) { $0.epoch = 2 }
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.map(\.header.epoch) == [1, 2])
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["epoch_changed"])
}

/// A coordinator whose binding or identity expires while the session is open stops holding `node.route` though its
/// entry and the epoch stay as they were: the client closes the session before its next call and opens none to it.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheCoordinatorsRouteExpires() async throws {
  let expiry = Fleet.start + 100
  let expiring: [(inout RosterIdentity) -> Void] = [
    { $0.bindings = [RoleBinding(role: "coordinator", scope: nil, expires: expiry)] },
    { $0.expires = expiry },
  ]
  for expire in expiring {
    let scene = try ClientFleet()
    let version3 = try scene.changingCoordinator(of: scene.roster, expire)
    let connected = try Connected(scene: scene, coordinatorRoster: version3)
    #expect(try await connected.client.send(listing).status == 200)
    scene.clock.advance(by: 101)
    await #expect(throws: ClientFailure.responderNotRouting(ClientFleet.coordinator)) {
      try await connected.client.send(listing)
    }
    #expect(connected.coordinator.closes == 1)
    #expect(connected.coordinator.hellos.count == 1)
    #expect(connected.coordinator.requests.count == 1)
    #expect(
      connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["responder_not_routing"])
  }
}

/// A role edited to drop `node.route` leaves the coordinator's entry and the epoch as they were: the client closes
/// the session before its next call all the same.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheCoordinatorsRoleStopsRouting()
  async throws
{
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  let version3 = try scene.successor(of: scene.roster) { document in
    for index in document.roles.indices where document.roles[index].name == "coordinator" {
      document.roles[index].grants.removeAll { $0.permission == "node.route" }
    }
  }
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  await #expect(throws: ClientFailure.responderNotRouting(ClientFleet.coordinator)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["responder_not_routing"])
}

/// With a session open, a roster past the bound is refreshed before the next call, so a suspension published since
/// closes the session: closure depends on the roster the client holds.
@Test(.timeLimit(.minutes(1))) func anOpenSessionRefreshesAStaleRosterBeforeItsNextCall() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  let suspended = try scene.changingCoordinator(of: scene.roster) { $0.status = .suspended }
  connected.coordinator.adopt(suspended, checkpoint: try scene.fleet.checkpoint(of: suspended))
  await #expect(throws: ClientFailure.responderNotRouting(ClientFleet.coordinator)) {
    try await connected.client.send(listing)
  }
  #expect(connected.roster.held.head.rosterVersion == 3)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["roster_entry_changed"])
}

/// With a session open, a roster still past the bound after asking the directory ends the session, by default and so
/// for the command-line client: the client carries nothing more on a roster it cannot keep current.
@Test(.timeLimit(.minutes(1))) func anOpenSessionEndsWhenTheRosterCannotBeRefreshed() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["client_roster_stale"])
}

/// A roster that goes past the bound while the responder hint comes back opens no session: the client sends no hello
/// under it.
@Test(.timeLimit(.minutes(1))) func aRosterPastTheBoundByTheHintSendsNoHello() async throws {
  let connected = try Connected()
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound - 30))
  connected.coordinator.state.withLock { $0.responderTakes = 60 }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.hellos.isEmpty)
  #expect(connected.coordinator.requests.isEmpty)
}

/// A client made to keep its open session past the bound, as the worker is, carries on in it with a roster the
/// directory cannot refresh, but opens no new one once the coordinator loses it.
@Test(.timeLimit(.minutes(1))) func aSessionKeptPastTheBoundCarriesOnButNoneOpens() async throws {
  let connected = try Connected(staleRosterSessionMaximumAge: .seconds(43_200))
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 0)
  #expect(connected.coordinator.requests.count == 2)
  connected.coordinator.restart()
  await #expect(throws: ClientFailure.outcomeUnknown(.rosterStale)) {
    try await connected.client.send(listing)
  }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["session_unknown"])
}

/// A session kept past the bound is kept up to its maximum age, timed from before the hello on the client's monotonic
/// clock and not on the coordinator's word: once older it ends as `client_session_aged`, and none opens after it.
@Test(.timeLimit(.minutes(1))) func aSessionKeptPastTheBoundEndsOnceOlderThanItsMaximumAge() async throws {
  // The 10 s the accept takes count toward the session's age.
  let connected = try Connected(acceptTakes: .seconds(10), staleRosterSessionMaximumAge: .seconds(300))
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  connected.monotonic.advance(by: .seconds(290))
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .milliseconds(1))
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.requests.count == 2)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["client_session_aged"])
}

/// A session that grows too old while the directory cannot be reached ends as aged all the same, and the request
/// fails as the directory read did, unreachable, not as a roster the directory answered for: that is an outage.
@Test(.timeLimit(.minutes(1))) func aSessionAgedWithTheDirectoryUnreachableFailsAsUnreachable() async throws {
  let connected = try Connected(staleRosterSessionMaximumAge: .seconds(300))
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  connected.coordinator.directory.state.withLock { $0.unreachable = true }
  connected.monotonic.advance(by: .seconds(301))
  await #expect(throws: ClientFailure.unreachable) { try await connected.client.send(listing) }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["client_session_aged"])
}

/// The maximum age holds only while the roster is past the bound: with a fresh roster the session is the
/// coordinator's to age, however long it has been open.
@Test(.timeLimit(.minutes(1))) func aSessionUnderAFreshRosterIsKeptPastTheMaximumAge() async throws {
  let connected = try Connected(staleRosterSessionMaximumAge: .seconds(300))
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(3_600))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 0)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.coordinator.requests.count == 2)
}

/// A session kept past the bound is judged against the roster held, stale or not: one the directory delivers that
/// suspends the coordinator, with no checkpoint to make it fresh, closes the session, and none opens after it.
@Test(.timeLimit(.minutes(1))) func aSessionKeptPastTheBoundClosesForTheRosterHeld() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene, staleRosterSessionMaximumAge: .seconds(43_200))
  #expect(try await connected.client.send(listing).status == 200)
  scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  let suspended = try scene.changingCoordinator(of: scene.roster) { $0.status = .suspended }
  connected.coordinator.adopt(suspended, checkpoint: nil)
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.roster.held.head.rosterVersion == 3)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["roster_entry_changed"])
}

// MARK: The maximum age the accept states

/// A session with less than its margin left of the maximum age the accept stated is closed before the next request,
/// then a new one opens and carries it: no exchange is refused for it. The margin is the client's default, 30 s, which
/// the command-line client and the TUI take, and the age runs from just after the accept passes its checks, so the
/// 10 s the accept takes to come back do not count.
@Test(.timeLimit(.minutes(1))) func aSessionCloseToItsStatedMaximumAgeIsReopenedBeforeTheRequest()
  async throws
{
  let ended = Mutex<[ClientSessionEnd]>([])
  let connected = try Connected(
    acceptTakes: .seconds(10), onSessionEnded: { end in ended.withLock { $0.append(end) } },
    maximumAgeSeconds: 3_600)
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(3_570))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 1)
  connected.monotonic.advance(by: .milliseconds(1))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.closes == 1)
  // Closed first: no session of the client's was open as its next hello came, so none could be ended for it.
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.coordinator.requests.count == 3)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
  #expect(ended.withLock { $0 } == [.expiring])
}

/// The margin is capped at a tenth of the stated maximum age, so a short session keeps most of its life: a 60 s margin
/// on a 300 s session reopens with 30 s left, not 60.
@Test(.timeLimit(.minutes(1))) func theReopenMarginIsCappedAtATenthOfTheStatedMaximumAge() async throws {
  let connected = try Connected(maximumAgeSeconds: 300, reopenMargin: .seconds(60))
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(270))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 1)
  connected.monotonic.advance(by: .milliseconds(1))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
}

/// A lead, as a worker gives its claim session for the longest claim wait, is kept free beside the margin: with 300 s
/// stated, a 5 s margin and a 25 s lead, the session carries a request with 30 s left, and one with 24 s left, as a
/// claim sent at 276 s, is sent in a new session.
@Test(.timeLimit(.minutes(1))) func aLeadIsKeptFreeBesideTheMargin() async throws {
  let connected = try Connected(maximumAgeSeconds: 300, reopenMargin: .seconds(5), reopenLead: .seconds(25))
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(270))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 1)
  connected.monotonic.advance(by: .seconds(6))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
}

/// A lead of at least half the stated age is dropped, so a short session is not reopened after almost every request:
/// with 50 s stated and a 25 s lead, the session is reopened by its 5 s margin alone.
@Test(.timeLimit(.minutes(1))) func aLeadOfHalfTheStatedAgeOrMoreIsDropped() async throws {
  let connected = try Connected(maximumAgeSeconds: 50, reopenMargin: .seconds(5), reopenLead: .seconds(25))
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(45))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 1)
  connected.monotonic.advance(by: .milliseconds(1))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
}

/// A client and the session it holds, sent one request, then aged past its reopen margin, so the next request closes
/// it before the hello: that request is sent by the caller.
private func expiringSession(
  closeRetries: Int64 = SessionClient.defaultCloseRetries,
  onSessionEnded: (@Sendable (ClientSessionEnd) -> Void)? = nil,
  carrier: ((SessionCoordinator) -> any SessionCarrier)? = nil
) async throws -> Connected {
  let connected = try Connected(
    onSessionEnded: onSessionEnded, maximumAgeSeconds: 3_600, closeRetries: closeRetries, carrier: carrier)
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(3_571))
  return connected
}

/// The `close` a client sends before its next hello is sent again when no answer comes back, up to its close retries,
/// so the coordinator has ended the session before the hello: no session of the client's is open as the hello comes,
/// so none is ended to make room. The default is 2 retries, out of a range of 0 to 5.
@Test(.timeLimit(.minutes(1)), arguments: [0, 2, 5] as [Int64])
func aCloseWithNoAnswerIsSentAgainBeforeTheNextHello(retries: Int64) async throws {
  #expect(SessionClient.defaultCloseRetries == 2)
  #expect(SessionClient.closeRetriesRange == 0...5)
  let connected = try await expiringSession(closeRetries: retries)
  connected.coordinator.state.withLock { $0.closesLost = Int(retries) }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 0)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
}

/// A `close` the coordinator took, whose answer was lost, is answered `session_unknown` when sent again: the session
/// has ended, so it counts as closed, and nothing more is sent.
@Test(.timeLimit(.minutes(1))) func aCloseAnsweredSessionUnknownWhenSentAgainCountsAsClosed() async throws {
  let connected = try await expiringSession()
  connected.coordinator.state.withLock { $0.closeAnswersLost = 1 }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
}

/// A `close` with no answer after every retry is given up on: the client logs `session_close_unconfirmed` with the
/// session's id, then opens the next session all the same, so the request is still sent. The session ends as it would
/// have, so a worker counts the reopen under its usual reason.
@Test(.timeLimit(.minutes(1)), arguments: [0, 2, 5] as [Int64])
func aCloseUnansweredAfterEveryRetryIsLoggedAndTheClientOpensAnyway(retries: Int64) async throws {
  let ended = Mutex<[ClientSessionEnd]>([])
  let connected = try await expiringSession(
    closeRetries: retries, onSessionEnded: { end in ended.withLock { $0.append(end) } })
  let closing = try #require(connected.log.entries("session_opened").first?.metadata["session_id"])
  connected.coordinator.state.withLock { $0.closesLost = Int(retries) + 2 }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 1)
  #expect(connected.coordinator.closes == 0)
  #expect(connected.coordinator.openAtHello == [false, true])
  let unconfirmed = try #require(connected.log.entries("session_close_unconfirmed").first)
  #expect(connected.log.entries("session_close_unconfirmed").count == 1)
  #expect(unconfirmed.level == .warning)
  #expect(unconfirmed.metadata["session_id"] == closing)
  #expect(unconfirmed.metadata["responder"] == "\(ClientFleet.coordinator)")
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
  #expect(ended.withLock { $0 } == [.expiring])
}

/// A `close` refused for any reason but `session_unknown`, as by a coordinator that cannot answer sessions now, was
/// answered, so it is not sent again; but nothing says the session ended, so it is logged as unconfirmed.
@Test(.timeLimit(.minutes(1))) func aCloseRefusedForAnotherReasonIsNotSentAgainAndIsUnconfirmed()
  async throws
{
  let connected = try await expiringSession()
  connected.coordinator.state.withLock {
    $0.refusesNextClose = CoordinatorProblem(status: 503, reason: "session_unavailable")
  }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.state.withLock { $0.refusesNextClose } == nil)
  #expect(connected.coordinator.closes == 0)
  #expect(connected.coordinator.openAtHello == [false, true])
  #expect(connected.log.entries("session_close_unconfirmed").count == 1)
}

/// The `close` sent at exit, when no hello follows, is sent once: its answer is not waited on for anything.
@Test(.timeLimit(.minutes(1))) func theCloseAtExitIsSentOnce() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.coordinator.state.withLock { $0.closesLost = 2 }
  await connected.client.close()
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 1)
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["closed"])
}

/// A `close` lost as the coordinator's entry in the client's roster changes is sent again before the next hello, as one
/// lost as the session expires is.
@Test(.timeLimit(.minutes(1))) func aCloseLostAsTheCoordinatorsEntryChangesIsSentAgain() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  let version3 = try scene.changingCoordinator(of: scene.roster) { $0.labels = ["dispatch"] }
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  connected.coordinator.state.withLock { $0.closesLost = 1 }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 0)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["roster_entry_changed"])
}

/// A `close` lost as the session ends for a roster past the bound is sent again too, though the client opens no
/// session until its roster is fresh: the next hello comes later, and the session must be gone by then.
@Test(.timeLimit(.minutes(1))) func aCloseLostAsTheRosterGoesStaleIsSentAgain() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  connected.coordinator.state.withLock { $0.closesLost = 1 }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 0)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
}

/// A `close` lost as a session kept past the bound ends for its age is sent again too, for the same reason.
@Test(.timeLimit(.minutes(1))) func aCloseLostAsASessionKeptPastTheBoundAgesIsSentAgain() async throws {
  let connected = try Connected(staleRosterSessionMaximumAge: .seconds(300))
  #expect(try await connected.client.send(listing).status == 200)
  connected.scene.clock.advance(by: TimeInterval(RosterStaleness.otherWorkBound + 1))
  connected.monotonic.advance(by: .seconds(301))
  connected.coordinator.state.withLock { $0.closesLost = 1 }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.coordinator.state.withLock { $0.closesLost } == 0)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["client_session_aged"])
}

/// Every attempt at a `close` before a hello, the retries included, fits in one deadline, the library carrier's limit
/// on one request: a close whose answer never comes is given up on once that has passed on the client's monotonic
/// clock, with no retry after, and the client opens the next session all the same.
@Test(.timeLimit(.minutes(1))) func theCloseBeforeAHelloIsHeldToOneDeadline() async throws {
  #expect(SessionClient.closeDeadline == .seconds(Int64(APICarrier<Client>.limits.resourceTimeout)))
  let stalling = Mutex<StallingCloseCarrier?>(nil)
  let connected = try await expiringSession(carrier: { coordinator in
    let carrier = StallingCloseCarrier(coordinator)
    stalling.withLock { $0 = carrier }
    return carrier
  })
  let (carrier, client) = (try #require(stalling.withLock { $0 }), connected.client)
  let sending = Task { try await client.send(listing) }
  try await eventually { carrier.closes == 1 && connected.monotonic.sleeperCount == 1 }
  connected.monotonic.advance(by: SessionClient.closeDeadline - .milliseconds(1))
  #expect(connected.monotonic.sleeperCount == 1)
  connected.monotonic.advance(by: .milliseconds(1))
  #expect(try await sending.value.status == 200)
  #expect(carrier.closes == 1)
  #expect(connected.log.entries("session_close_unconfirmed").count == 1)
  #expect(connected.coordinator.openAtHello == [false, true])
}

/// A `close` cut short as its caller is canceled is not sent again, and not logged as unconfirmed: nothing more is to
/// be sent for it.
@Test(.timeLimit(.minutes(1))) func aCloseCutShortByCancellationIsNotSentAgainOrLogged() async throws {
  let stalling = Mutex<StallingCloseCarrier?>(nil)
  let connected = try await expiringSession(carrier: { coordinator in
    let carrier = StallingCloseCarrier(coordinator)
    stalling.withLock { $0 = carrier }
    return carrier
  })
  let (carrier, client) = (try #require(stalling.withLock { $0 }), connected.client)
  let sending = Task { try await client.send(listing) }
  try await eventually { carrier.closes == 1 }
  sending.cancel()
  // However the canceled send ends, it must end: one still waiting on its close fails here, at the wait's bound.
  do { _ = try await value(of: sending) } catch { #expect(!(error is TaskDidNotFinish)) }
  #expect(carrier.closes == 1)
  #expect(connected.log.entries("session_close_unconfirmed").isEmpty)
  #expect(connected.monotonic.sleeperCount == 0)
}

/// The coordinator behind a carrier on which every `close` frame stalls until its task is canceled, as on a path that
/// takes it and never answers.
private final class StallingCloseCarrier: SessionCarrier {
  private let coordinator: SessionCoordinator
  private let sent = Mutex(0)

  init(_ coordinator: SessionCoordinator) { self.coordinator = coordinator }

  /// The `close` frames sent so far.
  var closes: Int { sent.withLock { $0 } }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await coordinator.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await coordinator.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await coordinator.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    // The frame's type is its third byte; 4 is a close.
    if frame.count > 2, frame[frame.startIndex + 2] == 4 {
      sent.withLock { $0 += 1 }
      try await Task.sleep(for: .seconds(600))
    }
    return try await coordinator.exchange(frame)
  }
}

/// The deadline holds even on a carrier that goes on with a `close` once canceled, as one whose request in flight
/// stops only at its own limit: the client gives up on the close at the deadline without waiting for that attempt,
/// opens the next session, and the attempt left running holds nothing of the client's.
@Test(.timeLimit(.minutes(1))) func theCloseDeadlineHoldsOnACarrierThatIgnoresCancellation() async throws {
  let parking = Mutex<ParkingCloseCarrier?>(nil)
  defer { parking.withLock { $0 }?.release() }
  weak var clientAfterward: SessionClient?
  do {
    let connected = try await expiringSession(carrier: { coordinator in
      let carrier = ParkingCloseCarrier(coordinator)
      parking.withLock { $0 = carrier }
      return carrier
    })
    let (carrier, client) = (try #require(parking.withLock { $0 }), connected.client)
    clientAfterward = client
    let sending = Task { try await client.send(listing) }
    try await eventually { carrier.closes == 1 && connected.monotonic.sleeperCount == 1 }
    connected.monotonic.advance(by: SessionClient.closeDeadline)
    #expect(try await value(of: sending).status == 200)
    #expect(carrier.closes == 1)
    #expect(carrier.parked == 1)
    #expect(connected.log.entries("session_close_unconfirmed").count == 1)
    #expect(connected.coordinator.openAtHello == [false, true])
  }
  try await eventually { clientAfterward == nil }
  #expect(parking.withLock { $0 }?.parked == 1)
}

/// The coordinator behind a carrier on which every `close` frame waits, canceled or not, until the test releases it,
/// and then goes unanswered; one sent after the release goes unanswered at once.
private final class ParkingCloseCarrier: SessionCarrier {
  private struct State {
    var closes = 0
    var waiting: [CheckedContinuation<Void, Never>] = []
    var isReleased = false
  }

  private let coordinator: SessionCoordinator
  private let state = Mutex(State())

  init(_ coordinator: SessionCoordinator) { self.coordinator = coordinator }

  /// The `close` frames sent so far.
  var closes: Int { state.withLock { $0.closes } }

  /// The `close` frames waiting on the release.
  var parked: Int { state.withLock { $0.waiting.count } }

  /// Lets every `close` waiting go on, unanswered.
  func release() {
    let waiting = state.withLock { state in
      state.isReleased = true
      defer { state.waiting = [] }
      return state.waiting
    }
    for continuation in waiting { continuation.resume() }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await coordinator.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await coordinator.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await coordinator.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    // The frame's type is its third byte; 4 is a close.
    guard frame.count > 2, frame[frame.startIndex + 2] == 4 else {
      return try await coordinator.exchange(frame)
    }
    await withCheckedContinuation { continuation in
      let isReleased = state.withLock { state in
        state.closes += 1
        if !state.isReleased { state.waiting.append(continuation) }
        return state.isReleased
      }
      if isReleased { continuation.resume() }
    }
    throw CarrierUnanswered()
  }
}

private struct CarrierUnanswered: Error {}

/// An accept that states no maximum age, as one of an older coordinator, leaves the session as before: however long
/// it has been open, the client closes nothing early.
@Test(.timeLimit(.minutes(1))) func aSessionWhoseAcceptStatedNoMaximumAgeIsNeverReopenedEarly() async throws {
  let connected = try Connected()
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(172_800))
  #expect(try await connected.client.send(listing).status == 200)
  try await connected.client.renewIfExpiring()
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.coordinator.closes == 0)
}

/// A session left idle is renewed when asked once it has less than its margin left: closed, then a new one opened, with
/// no request. Asked earlier, or with no session open, nothing is sent.
@Test(.timeLimit(.minutes(1))) func anIdleSessionIsRenewedOnceItHasLessThanItsMarginLeft() async throws {
  let connected = try Connected(maximumAgeSeconds: 300)
  try await connected.client.renewIfExpiring()
  #expect(connected.coordinator.hellos.isEmpty)
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(270))
  try await connected.client.renewIfExpiring()
  #expect(connected.coordinator.hellos.count == 1)
  connected.monotonic.advance(by: .milliseconds(1))
  try await connected.client.renewIfExpiring()
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.openAtHello == [false, false])
  #expect(connected.coordinator.requests.count == 1)
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
}

/// A request waiting for its answer, as a claim waits for work, is never cut by a renewal: asked while it waits, the
/// client does nothing, and the request is answered in its own session. The next request finds that session expiring,
/// closes it, and opens a new one first.
@Test(.timeLimit(.minutes(1))) func aRenewalNeverCutsARequestInFlight() async throws {
  let held = Mutex<HoldingCarrier?>(nil)
  let connected = try Connected(
    maximumAgeSeconds: 300,
    carrier: { coordinator in
      let carrier = HoldingCarrier(coordinator)
      held.withLock { $0 = carrier }
      return carrier
    })
  let carrier = try #require(held.withLock { $0 })
  #expect(try await connected.client.send(listing).status == 200)
  carrier.holdRequests()
  let waiting = Task { try await connected.client.send(listing) }
  try await eventually { carrier.holding == 1 }
  connected.monotonic.advance(by: .seconds(299))
  try await connected.client.renewIfExpiring()
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.coordinator.closes == 0)
  carrier.release()
  #expect(try await waiting.value.status == 200)
  #expect(connected.coordinator.requests.count == 2)
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
}

/// The coordinator behind a carrier that, once told, holds each request frame until let go, as a claim is held while it
/// waits for work.
private final class HoldingCarrier: SessionCarrier {
  private let coordinator: SessionCoordinator
  private let state = Mutex<(holds: Bool, held: [CheckedContinuation<Void, Never>])>((false, []))

  init(_ coordinator: SessionCoordinator) { self.coordinator = coordinator }

  /// The request frames held now.
  var holding: Int { state.withLock { $0.held.count } }

  func holdRequests() { state.withLock { $0.holds = true } }

  /// Lets every frame held go on, and holds none after.
  func release() {
    let held = state.withLock { state in
      state.holds = false
      defer { state.held = [] }
      return state.held
    }
    for frame in held { frame.resume() }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try await coordinator.directory(request)
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { try await coordinator.responder() }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> { try await coordinator.open(hello) }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    // The frame's type is its third byte; 2 is a request.
    if frame.count > 2, frame[frame.startIndex + 2] == 2 {
      await withCheckedContinuation { continuation in
        let holds = state.withLock { state in
          if state.holds { state.held.append(continuation) }
          return state.holds
        }
        if !holds { continuation.resume() }
      }
    }
    return try await coordinator.exchange(frame)
  }
}

/// A roster change that leaves the coordinator's entry and the epoch as they were keeps the session.
@Test(.timeLimit(.minutes(1))) func anUnrelatedRosterChangeKeepsTheSession() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  #expect(try await connected.client.send(listing).status == 200)
  let version3 = try scene.successor(of: scene.roster) { $0.minimumEngineVersion = "0.0.1" }
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 0)
  #expect(connected.coordinator.hellos.count == 1)
}

/// A request that breaks the inner encoding is refused before anything is sealed, and the session goes on.
@Test(.timeLimit(.minutes(1))) func aRequestThatIsNoMessageIsRefusedLocally() async throws {
  let connected = try Connected()
  await #expect(throws: ClientFailure.frame(.invalidMessage)) {
    try await connected.client.send(SessionRequest(method: "get", path: "/jobs"))
  }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 1)
}

// MARK: Retries and refreshes

/// A request frame the coordinator refuses as `frame_refused` or `frame_rejected`, or for a frame's own reason, ends the
/// session: the client opens a new one once and sends the request again. The coordinator answers every frame it
/// refuses with 400.
@Test(.timeLimit(.minutes(1))) func aRefusedFrameIsSentAgainInANewSession() async throws {
  for reason in [
    "frame_refused", "frame_rejected", FrameRejection.counterOutOfOrder.rawValue,
    FrameRejection.unsealFailed.rawValue,
  ] {
    let connected = try Connected()
    connected.coordinator.state.withLock {
      $0.refusesNextRequest = CoordinatorProblem(status: 400, reason: reason)
    }
    #expect(try await connected.client.send(listing).status == 200)
    #expect(connected.coordinator.hellos.count == 2)
    #expect(connected.coordinator.requests.count == 1)
    #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["frame_rejected"])
  }
}

/// A refusal that is no frame's, such as an unavailable coordinator, ends the session and is not sent again: the
/// request frame left, so the outcome is unknown.
@Test(.timeLimit(.minutes(1))) func aRefusalOfAnotherKindIsNotSentAgain() async throws {
  let unavailable = CoordinatorProblem(status: 503, reason: "unavailable", retryAfterSeconds: 5)
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.refusesNextRequest = unavailable }
  await #expect(throws: ClientFailure.outcomeUnknown(.refused(unavailable))) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["exchange_refused"])
}

/// A client that leaves every resend to its caller, as the worker does, sends nothing again after any of the answers
/// that would have it resend: the session ends, the request is an outcome unknown, since it may have run, as when a
/// copy of its frame was opened first and its own frame is refused out of order, and the next call opens a new
/// session. The hook hears why each session ended.
@Test(.timeLimit(.minutes(1))) func aClientLeftToResendSendsNothingAgain() async throws {
  // Each way to lose the session, why it ends, and whether the coordinator opened the request lost.
  let scenarios: [(@Sendable (SessionCoordinator) -> Void, ClientSessionEnd, opened: Int)] = [
    ({ $0.restart() }, .sessionUnknown, 0),
    ({ $0.state.withLock { $0.altersNextResponse = true } }, .frameRejected, 1),
    (
      {
        $0.state.withLock {
          $0.refusesNextRequest = CoordinatorProblem(
            status: 400, reason: FrameRejection.counterOutOfOrder.rawValue)
        }
      }, .frameRejected, 0
    ),
    ({ $0.state.withLock { $0.closesNextRequest = true } }, .peerClosed, 0),
  ]
  for (lose, reason, opened) in scenarios {
    let ended = Mutex<[ClientSessionEnd]>([])
    let connected = try Connected(
      resends: false, onSessionEnded: { end in ended.withLock { $0.append(end) } })
    #expect(try await connected.client.send(listing).status == 200)
    lose(connected.coordinator)
    do {
      _ = try await connected.client.send(listing)
      Issue.record("a lost session's request was answered")
    } catch {
      guard case .outcomeUnknown = error else {
        Issue.record("a lost session's request failed as \(error)")
        continue
      }
    }
    #expect(connected.coordinator.hellos.count == 1)
    #expect(connected.coordinator.requests.count == 1 + opened)
    #expect(ended.withLock { $0 } == [reason])
    #expect(try await connected.client.send(listing).status == 200)
    #expect(connected.coordinator.hellos.count == 2)
    #expect(connected.coordinator.requests.count == 2 + opened)
  }
}

/// Left to resend, the client still tells a request that never left from one that may have run.
@Test(.timeLimit(.minutes(1))) func aClientLeftToResendTellsNotSentFromUnknown() async throws {
  let unopened = try Connected(resends: false)
  unopened.coordinator.state.withLock { $0.blocksHellos = true }
  await #expect(throws: ClientFailure.unreachable) { try await unopened.client.send(listing) }

  let forgotten = try Connected(resends: false)
  #expect(try await forgotten.client.send(listing).status == 200)
  forgotten.coordinator.restart()
  await #expect(
    throws: ClientFailure.outcomeUnknown(.refused(CoordinatorProblem(status: 401, reason: "session_unknown")))
  ) { try await forgotten.client.send(listing) }
  #expect(forgotten.coordinator.hellos.count == 1)
}

/// A `close` in answer to a request ends the session: the client opens a new one once and sends the request again.
@Test(.timeLimit(.minutes(1))) func aCloseInAnswerToARequestIsSentAgainInANewSession() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.closesNextRequest = true }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.count == 2)
  #expect(connected.coordinator.requests.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["peer_closed"])
}

/// A copy of the request frame that someone on the path delivers first is carried out, and the client's own frame
/// is refused as out of order, or a frame sealed after the copy's response does not open here. The client sends the
/// same bytes once more in a new session: a read runs a second time and is answered.
@Test(.timeLimit(.minutes(1))) func aReadSentAgainAfterACopyRanFirstRunsTwiceAndIsAnswered() async throws {
  // How the coordinator answers the client's own frame, after the copy, and why the session ends.
  let answers: [(@Sendable (inout SessionCoordinator.State) -> Void, ClientSessionEnd)] = [
    ({ _ in }, .frameRejected),
    ({ $0.closesNextRequest = true }, .frameRejected),
  ]
  for (answer, reason) in answers {
    let connected = try Connected()
    connected.coordinator.state.withLock {
      $0.opensACopyOfNextRequestFirst = true
      answer(&$0)
    }
    #expect(try await connected.client.send(listing).status == 200)
    #expect(connected.coordinator.requests == [listing, listing])
    #expect(connected.coordinator.hellos.count == 2)
    #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["\(reason.rawValue)"])
  }
}

/// A signed request sent again after its frame left is the same bytes, so the coordinator carries it out once. One it
/// answers `replayed` may have run the first time, so it is an outcome unknown, not a refusal: after a copy carried
/// out first, and after a session lost under the request.
@Test(.timeLimit(.minutes(1))) func aRequestSentAgainAndRefusedAsAReplayIsAnOutcomeUnknown() async throws {
  let signed = SessionRequest(
    method: "POST", path: "/directory", contentType: "application/vnd.cerebryte.signed-object",
    body: Data("signed".utf8))
  let losses: [@Sendable (inout SessionCoordinator.State) -> Void] = [
    { $0.opensACopyOfNextRequestFirst = true },
    { $0.answersNextRequestUnknown = true },
  ]
  for lose in losses {
    let connected = try Connected()
    connected.coordinator.state.withLock {
      $0.answersRepeats = SessionCoordinator.replayed
      lose(&$0)
    }
    await #expect(
      throws: ClientFailure.outcomeUnknown(.refused(CoordinatorProblem(status: 409, reason: "replayed")))
    ) { try await connected.client.send(signed) }
    #expect(connected.coordinator.requests == [signed, signed])
    #expect(connected.coordinator.hellos.count == 2)
  }
}

/// A request sent again after its frame left is checked again in full, so any refusal of it may follow a first copy
/// that ran, which spent the budget or the standing the second is refused for: each is an outcome unknown, with its
/// status and reason.
@Test(.timeLimit(.minutes(1))) func aRequestSentAgainAndRefusedForAnyReasonIsAnOutcomeUnknown() async throws {
  let json = "application/json; charset=utf-8"
  for (status, body, reason) in [
    (429, #"{"reason":"rate_limited"}"#, "rate_limited"),
    (503, #"{"reason":"roster_unavailable"}"#, "roster_unavailable"),
    (409, #"{"reason":"conflict"}"#, "conflict"),
    (403, #"{"reason":"permission_denied"}"#, "permission_denied"),
    (409, #"{"reason":"Not A Reason"}"#, ProblemReason.unrecognized),
    (500, "", ProblemReason.unrecognized),
  ] {
    let connected = try Connected()
    connected.coordinator.state.withLock {
      $0.answersRepeats = SessionResponse(
        status: status, contentType: body.isEmpty ? nil : json, body: Data(body.utf8))
      $0.opensACopyOfNextRequestFirst = true
    }
    await #expect(
      throws: ClientFailure.outcomeUnknown(.refused(CoordinatorProblem(status: status, reason: reason))),
      "\(status) \(reason)"
    ) { try await connected.client.send(listing) }
    #expect(connected.coordinator.hellos.count == 2, "\(status) \(reason)")
  }
}

/// A request sent again and answered with a success is answered. One refused `roster_changed` is that refusal too:
/// the coordinator refuses it before recording anything of it, so its caller may send the same bytes again.
@Test(.timeLimit(.minutes(1))) func aRequestSentAgainAndAnsweredOrRefusedForARosterChangeIsItsAnswer()
  async throws
{
  let json = "application/json; charset=utf-8"
  for answer in [
    SessionResponse(status: 200, contentType: json, body: Data(#"{"reason":"replayed"}"#.utf8)),
    SessionResponse(status: 409, contentType: json, body: Data(#"{"reason":"roster_changed"}"#.utf8)),
  ] {
    let connected = try Connected()
    connected.coordinator.state.withLock {
      $0.answersRepeats = answer
      $0.opensACopyOfNextRequestFirst = true
    }
    #expect(try await connected.client.send(listing) == answer)
    #expect(connected.coordinator.hellos.count == 2)
  }
}

/// A request sent once and refused `replayed` was the coordinator's answer to it: the response is answered as it is.
@Test(.timeLimit(.minutes(1))) func aReplayRefusalOfARequestSentOnceIsItsResponse() async throws {
  let connected = try Connected()
  connected.coordinator.state.withLock { $0.answersRepeats = SessionCoordinator.replayed }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(try await connected.client.send(listing) == SessionCoordinator.replayed)
  #expect(connected.coordinator.hellos.count == 1)
}

/// A hello refused as `stale_epoch`, from a coordinator that moved to a new epoch the client has not seen, makes
/// the client catch up through the directory and shake hands again under the new epoch.
@Test(.timeLimit(.minutes(1))) func aHelloUnderAnOldEpochIsCaughtUpFromOnce() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  let version3 = try scene.successor(of: scene.roster) { $0.epoch = 2 }
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  connected.coordinator.state.withLock { $0.refusesNextHello = "stale_epoch" }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.map(\.header.epoch) == [1, 2])
  #expect(connected.roster.held.head.rosterVersion == 3)
}

/// A hint that only a newer roster lists as routing is followed only once that roster is fresh too: one the
/// directory serves with no checkpoint for it leaves the client stale, and it sends no hello.
@Test(.timeLimit(.minutes(1))) func aHintListedOnlyInAnUncheckpointedRosterIsRefusedAsStale() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene)
  let routerKey = try SoftwareCompositeSigningKey()
  let version3 = try scene.successor(of: scene.roster) { document in
    document.identities.append(
      RosterIdentity(
        id: "router-2", kind: .node, owner: "operator",
        identityKey: RosterPublicKey(
          publicKey: routerKey.publicKey.rawRepresentation,
          protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
        presenceKey: nil, deviceClass: "mac", labels: [],
        bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)], status: .active, expires: nil,
        capacityCaps: Fleet.defaultCaps))
  }
  connected.coordinator.directory.publish(version3, checkpoint: nil)
  connected.coordinator.state.withLock { $0.hint = "router-2" }
  await #expect(throws: ClientFailure.rosterStale) { try await connected.client.send(listing) }
  #expect(connected.roster.held.head.rosterVersion == 3)
  #expect(connected.coordinator.hellos.isEmpty)
}

// MARK: Routed sessions

private let toTheGateway = SessionResponderChoice.serving(.model, id: ClientFleet.gateway)

/// The default client asks for the hint and opens a session with the coordinator, as before: its hello is addressed
/// to `coordinator`, and what it logs and hands on names the coordinator's service.
@Test(.timeLimit(.minutes(1))) func theDefaultClientOpensToTheCoordinatorByTheHint() async throws {
  let opened = Mutex<[OpenedSession]>([])
  let connected = try Connected(onSessionOpened: { session in opened.withLock { $0.append(session) } })
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hints == 1)
  let hello = try #require(connected.coordinator.hellos.first)
  #expect(hello.header.audience == "coordinator")
  #expect(
    try StrictJSONBody.decode(SessionHelloBody.self, from: hello.body).responder == ClientFleet.coordinator)
  #expect(opened.withLock { $0.map(\.service) } == [.coordinator])
  #expect(connected.log.entries("session_opened").first?.metadata["service"] == "coordinator")
}

/// A client for the model service names its gateway: it asks for no hint, and once its roster lists the gateway as
/// holding `node.model.serve` it sends a hello addressed to the gateway, which the gateway accepts and finishes.
@Test(.timeLimit(.minutes(1))) func aClientForTheModelServiceOpensToTheGatewayItNames() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster)
  let connected = try Connected(scene: scene, coordinatorRoster: version3, responder: toTheGateway)
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hints == 0)
  #expect(connected.coordinator.directory.directoryRequests.isEmpty)
  let hello = try #require(connected.coordinator.hellos.first)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(hello.header.audience == ClientFleet.gateway)
  #expect(try StrictJSONBody.decode(SessionHelloBody.self, from: hello.body).responder == ClientFleet.gateway)
  #expect(try await connected.client.openedSession().service == .model)
  let opened = try #require(connected.log.entries("session_opened").first)
  #expect(opened.metadata["responder"] == "\(ClientFleet.gateway)")
  #expect(opened.metadata["service"] == "model")
  await connected.client.close()
  #expect(connected.coordinator.closes == 1)
  #expect(connected.log.entries("session_closed").first?.metadata["service"] == "model")
}

/// A gateway the client's roster does not list yet: the client asks the directory once, and opens to it once the
/// newer roster lists it.
@Test(.timeLimit(.minutes(1))) func theClientRefreshesOnceForAGatewayItsRosterDoesNotList() async throws {
  let scene = try ClientFleet()
  let connected = try Connected(scene: scene, responder: toTheGateway)
  let version3 = try scene.servingGateway(of: scene.roster)
  connected.coordinator.adopt(version3, checkpoint: try scene.fleet.checkpoint(of: version3))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.directory.directoryRequests.count == 1)
  #expect(connected.roster.held.head.rosterVersion == 3)
  #expect(connected.coordinator.hellos.map(\.header.audience) == [ClientFleet.gateway])
  #expect(connected.coordinator.hints == 0)
}

/// A node the client's roster does not list as holding `node.model.serve`, even after asking the directory once, is
/// refused without a hello: one unknown, a worker, and the coordinator, which routes but does not serve.
@Test(.timeLimit(.minutes(1))) func theClientRefusesANamedNodeThatDoesNotServe() async throws {
  for named in [ClientFleet.gateway, Fleet.mac, ClientFleet.coordinator] {
    let connected = try Connected(responder: .serving(.model, id: named))
    await #expect(throws: ClientFailure.responderNotServing(named)) {
      try await connected.client.send(listing)
    }
    #expect(ClientFailure.responderNotServing(named).reason == "responder_not_serving")
    #expect(connected.coordinator.hellos.isEmpty)
    #expect(connected.coordinator.hints == 0)
    #expect(connected.coordinator.directory.directoryRequests.count == 1)
    #expect(connected.log.entries("session_refused").first?.metadata["reason"] == "responder_not_serving")
  }
}

/// A role edited to drop `node.model.serve` leaves the gateway's entry and the epoch as they were: the client closes
/// the session before its next call, and opens none to the gateway.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheGatewayStopsServing() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster)
  let connected = try Connected(scene: scene, coordinatorRoster: version3, responder: toTheGateway)
  #expect(try await connected.client.send(listing).status == 200)
  let version4 = try scene.successor(of: version3) { document in
    for index in document.roles.indices where document.roles[index].name == "model-gateway" {
      document.roles[index].grants.removeAll { $0.permission == "node.model.serve" }
    }
  }
  connected.coordinator.adopt(version4, checkpoint: try scene.fleet.checkpoint(of: version4))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version4.encoded], rosterVersion: 4, checkpoint: try scene.fleet.checkpoint(of: version4)))
  await #expect(throws: ClientFailure.responderNotServing(ClientFleet.gateway)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["responder_not_serving"])
}

/// A client for a routed service refuses a node whose roster id is `coordinator` before it sends anything, even one
/// its roster lists as serving, as under development trust one node may both route and serve: the hello's audience
/// would be the coordinator's own. It asks for no hint and no roster.
@Test(.timeLimit(.minutes(1))) func theClientRefusesARoutedServiceWithANodeNamedCoordinator() async throws {
  let scene = try ClientFleet()
  #expect(scene.fleet.trust == .development)
  let key = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  let version3 = try scene.successor(of: scene.roster) { document in
    document.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
          Grant(permission: $0, scope: GrantScope(), condition: .none)
        }))
    document.identities.append(
      RosterIdentity(
        id: SessionHandshake.audience, kind: .node, owner: "operator",
        identityKey: RosterPublicKey(
          publicKey: key, protection: KeyProtection(mldsa: .hardware, ecdsa: .hardware)),
        presenceKey: nil, deviceClass: "mac", labels: [],
        bindings: ["coordinator", "model-gateway"].map { RoleBinding(role: $0, scope: nil, expires: nil) },
        status: .active, expires: nil, capacityCaps: Fleet.defaultCaps))
  }
  let evaluator = GrantEvaluator(roster: version3)
  for permission in [Permission.nodeRoute, .nodeModelServe] {
    #expect(
      evaluator.holds(permission, by: SessionHandshake.audience, evidence: .none, at: scene.clock.unixSeconds)
        == .allowed)
  }
  let connected = try Connected(
    scene: scene, coordinatorRoster: version3, responder: .serving(.model, id: SessionHandshake.audience))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version3.encoded], rosterVersion: 3, checkpoint: try scene.fleet.checkpoint(of: version3)))
  await #expect(throws: ClientFailure.responderNotServing(SessionHandshake.audience)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.hellos.isEmpty)
  #expect(connected.coordinator.hints == 0)
  #expect(connected.coordinator.directory.directoryRequests.isEmpty)
  let refused = try #require(connected.log.entries("session_refused").first)
  #expect(refused.metadata["reason"] == "responder_not_serving")
  #expect(refused.metadata["service"] == "model")
}

/// A routed session's `close` is sent again when no answer comes back, as the coordinator's is; given up on, it is
/// logged `session_close_unconfirmed` naming the gateway and the service.
@Test(.timeLimit(.minutes(1)), arguments: [2, 4]) func aRoutedSessionsCloseIsSentAgain(lost: Int) async throws
{
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster)
  let connected = try Connected(
    scene: scene, coordinatorRoster: version3, maximumAgeSeconds: 3_600, responder: toTheGateway)
  #expect(try await connected.client.send(listing).status == 200)
  connected.monotonic.advance(by: .seconds(3_571))
  connected.coordinator.state.withLock { $0.closesLost = lost }
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.hellos.map(\.header.audience) == [ClientFleet.gateway, ClientFleet.gateway])
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["expiring"])
  let unconfirmed = connected.log.entries("session_close_unconfirmed")
  if lost <= Int(SessionClient.defaultCloseRetries) {
    #expect(connected.coordinator.closes == 1)
    #expect(connected.coordinator.openAtHello == [false, false])
    #expect(unconfirmed.isEmpty)
  } else {
    #expect(connected.coordinator.closes == 0)
    #expect(connected.coordinator.openAtHello == [false, true])
    #expect(unconfirmed.count == 1)
    #expect(unconfirmed.first?.metadata["responder"] == "\(ClientFleet.gateway)")
    #expect(unconfirmed.first?.metadata["service"] == "model")
  }
}

/// A gateway suspended or revoked while its session is open: the client closes the session before its next call, as
/// its entry changed, and opens none to it, as it no longer serves.
@Test(.timeLimit(.minutes(1)), arguments: [IdentityStatus.suspended, .revoked])
func theClientClosesTheSessionWhenTheGatewayIsSuspendedOrRevoked(status: IdentityStatus) async throws {
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster)
  let connected = try Connected(scene: scene, coordinatorRoster: version3, responder: toTheGateway)
  #expect(try await connected.client.send(listing).status == 200)
  let version4 = try scene.successor(of: version3) { document in
    for index in document.identities.indices where document.identities[index].id == ClientFleet.gateway {
      document.identities[index].status = status
    }
  }
  connected.coordinator.adopt(version4, checkpoint: try scene.fleet.checkpoint(of: version4))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version4.encoded], rosterVersion: 4, checkpoint: try scene.fleet.checkpoint(of: version4)))
  await #expect(throws: ClientFailure.responderNotServing(ClientFleet.gateway)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["roster_entry_changed"])
}

/// A gateway whose binding expires while its session is open stops holding `node.model.serve`, its entry and the
/// epoch as they were: the client closes the session before its next call and opens none to it.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWhenTheGatewaysBindingExpires() async throws {
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster, expires: Fleet.start + 100)
  let connected = try Connected(scene: scene, coordinatorRoster: version3, responder: toTheGateway)
  #expect(try await connected.client.send(listing).status == 200)
  scene.clock.advance(by: 101)
  await #expect(throws: ClientFailure.responderNotServing(ClientFleet.gateway)) {
    try await connected.client.send(listing)
  }
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.count == 1)
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["responder_not_serving"])
}

/// When the epoch moves, the client closes its session with the gateway before its next call, and opens a new one to
/// the gateway under the new roster.
@Test(.timeLimit(.minutes(1))) func theClientClosesTheSessionWithTheGatewayWhenTheEpochChanges() async throws
{
  let scene = try ClientFleet()
  let version3 = try scene.servingGateway(of: scene.roster)
  let connected = try Connected(scene: scene, coordinatorRoster: version3, responder: toTheGateway)
  #expect(try await connected.client.send(listing).status == 200)
  let version4 = try scene.successor(of: version3) { $0.epoch = 2 }
  connected.coordinator.adopt(version4, checkpoint: try scene.fleet.checkpoint(of: version4))
  try connected.roster.receive(
    DeliveredRosters(
      rosters: [version4.encoded], rosterVersion: 4, checkpoint: try scene.fleet.checkpoint(of: version4)))
  #expect(try await connected.client.send(listing).status == 200)
  #expect(connected.coordinator.closes == 1)
  #expect(connected.coordinator.hellos.map(\.header.epoch) == [1, 2])
  #expect(connected.coordinator.hellos.map(\.header.audience) == [ClientFleet.gateway, ClientFleet.gateway])
  #expect(connected.log.entries("session_closed").map { $0.metadata["reason"] } == ["epoch_changed"])
}

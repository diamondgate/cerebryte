import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import Logging
import NIOCore
import Synchronization
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteSessionServer
@testable import CerebryteStorage

// A gateway's sign-in on its link, the one link held for each gateway, and the checks of a held link again against
// each roster adopted and its signer's last second of serving (docs/spec/link.md, "The sign-in" and "Limits").

/// A change to the roster, adopted once when it is next taken.
private final class PendingChange: Sendable {
  private let change = Mutex<(@Sendable (inout RosterDocument) -> Void)?>(nil)
  func set(_ change: @escaping @Sendable (inout RosterDocument) -> Void) {
    self.change.withLock { $0 = change }
  }
  func take() -> (@Sendable (inout RosterDocument) -> Void)? {
    change.withLock { change in
      defer { change = nil }
      return change
    }
  }
}

/// A coordinator whose roster binds ``Fleet/linux``, the gateway, to `model-gateway`, with its links, sign-ins and
/// session table.
private struct LinkScene {
  let scene: SessionScene
  let coordinator: Coordinator
  let log = CapturedLog()
  let links: GatewayLinks
  let signIns: GatewaySignIns
  let store: SessionStore
  /// The initiators waiting on routed frames, answered at once as the store ends their sessions.
  let waiters = RoutedWaiters()
  /// The links' instruments, shared as the coordinator's links share theirs.
  let instruments: LinkInstruments
  /// A change to the roster adopted once the links next read the roster, as a roster adopted while they are checked.
  let adoptingOnTheLinksRead = PendingChange()

  /// - Parameters:
  ///   - servingUntil: when the gateway's binding expires; never when nil.
  ///   - published: whether the coordinator holds a roster.
  ///   - adoptingDuringSignIn: a change to the roster adopted once the first sign-in has read the roster it is checked
  ///     under, as a roster adopted while it is checked.
  init(
    servingUntil: Int64? = nil, published: Bool = true, clockAheadOfMark: TimeInterval = 0,
    verifications: VerificationSlots? = nil, sessions: SessionSettings = SessionSettings(),
    adoptingDuringSignIn: (@Sendable (inout RosterDocument) -> Void)? = nil
  ) throws {
    scene = try SessionScene()
    try scene.adopt { document in
      document.roles.append(
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
      for index in document.identities.indices where document.identities[index].id == Fleet.linux {
        document.identities[index].bindings = [
          RoleBinding(role: "model-gateway", scope: nil, expires: servingUntil)
        ]
      }
    }
    coordinator = try Coordinator(
      roster: published ? scene.roster : RosterHolder(fleet: scene.fleet.fleetTrust),
      clockAheadOfMark: clockAheadOfMark)
    let roster = coordinator.roster
    let metrics = coordinator.queue.metrics
    let logger = Logger(label: "test") { [log] _ in log }
    let clockGuard = coordinator.clockGuard
    let scene = scene
    let adoptingOnTheLinksRead = adoptingOnTheLinksRead
    let links = GatewayLinks(
      clock: clockGuard.clock,
      roster: {
        let trust = roster.current
        if let change = adoptingOnTheLinksRead.take() {
          do { try scene.adopt(change) } catch { Issue.record(error) }
        }
        return trust
      }, metrics: metrics, logger: logger)
    self.links = links
    let store = SessionStore(
      settings: sessions, clock: clockGuard.clock, signingClock: clockGuard.rawClock,
      roster: { roster.current }, replayStore: InMemoryReplayStore(), metrics: metrics,
      alerts: alertSink(logger, metrics: metrics), logger: logger,
      frameFreshness: JobObjects.heartbeatFreshness,
      routedEnded: { [waiters] ends in
        links.tell(ends)
        waiters.ended(ends)
      })
    self.store = store
    let adopting = Mutex(adoptingDuringSignIn)
    signIns = GatewaySignIns(
      links: links, clockGuard: clockGuard,
      roster: {
        let trust = roster.current
        let change = adopting.withLock { change in
          defer { change = nil }
          return change
        }
        if let change {
          do { try scene.adopt(change) } catch { Issue.record(error) }
        }
        return trust
      },
      replayStore: coordinator.queue.replayStore, verifications: verifications, metrics: metrics,
      logger: logger)
    instruments = LinkInstruments(metrics: metrics, clock: clockGuard.rawClock, logger: logger)
  }

  var metrics: MetricRegistry { coordinator.queue.metrics }

  /// A link whose sign-in the scene checks, released as it closes and checked again as its signer's serving lapses;
  /// `before` runs ahead of each check, and `after` once it is done.
  func link(
    exchangeSeconds: Int64 = LinkSettings().exchangeSeconds,
    before: @escaping @Sendable () async -> Void = {}, after: @escaping @Sendable () -> Void = {}
  ) async throws -> TestLink {
    let signIns = signIns
    let links = links
    let store = store
    return try await TestLink(
      exchangeSeconds: exchangeSeconds, metrics: metrics, log: log, instruments: instruments,
      signIn: { object, handle in
        await before()
        defer { after() }
        return signIns.signIn(object, on: handle)
      },
      closed: links.release, servingLapsed: { links.recheck { store.sweepRouted(to: $0) } },
      ended: { gateway, id, reason in store.responderEnded(id, by: gateway, reason: reason) })
  }

  /// A gateway sign-in by `signer`, signed with its own key or `key`.
  func signIn(
    by signer: String = Fleet.linux, key: SoftwareCompositeSigningKey? = nil, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1
  ) throws -> Data {
    try coordinator.fleet.sign(
      .gatewaySignIn, body: Data(#"{"service":"model"}"#.utf8), by: signer,
      lifetime: GatewaySignIn.maximumLifetime,
      audience: GatewaySignIn.audience, epoch: epoch, rosterVersion: rosterVersion, signingKey: key)
  }

  /// Opens a link and signs it in as the gateway.
  func signedIn(exchangeSeconds: Int64 = LinkSettings().exchangeSeconds) async throws -> TestLink {
    let link = try await link(exchangeSeconds: exchangeSeconds)
    try await link.send(.signIn(try signIn()))
    #expect(try await link.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
    return link
  }

  /// Holds a routed hello by the laptop toward the gateway, forwarded as `requestID`.
  func forwardedHello(requestID: UInt64) throws -> SessionID {
    let trust = try scene.current
    let initiator = try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: scene.fleet.key(Fleet.laptop)), responder: Fleet.linux,
      service: .model, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen, clock: scene.clock)
    let hello = try store.openRouted(initiator.hello, as: SessionScene.coordinatorID, from: .direct)
    #expect(store.routedHelloForwarded(hello.sessionID, requestID: requestID))
    return hello.sessionID
  }

  func recheck() { links.recheck { [store] in store.sweepRouted(to: $0) } }

  /// What the coordinator does once it adopts a roster, and on each sweep: its session table is swept, then every
  /// link held is checked again.
  func adopted() {
    store.sweep()
    recheck()
  }

  func signIns(_ result: HandlingResult) -> Double? {
    metrics.value(MetricCatalog.gatewayLinkSignInsTotal, ["result": result.rawValue])
  }

  var heldLinks: Double? { metrics.value(MetricCatalog.gatewayLinks) }
}

// MARK: The sign-in

/// A sign-in that passes holds its link for its gateway: answered 200 with no body, counted and logged.
@Test(.timeLimit(.minutes(1))) func aSignInThatPassesHoldsTheLink() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  #expect(scene.links.link(for: Fleet.linux) === link.handle)
  #expect(scene.heldLinks == 1)
  #expect(scene.signIns(.accepted) == 1)
  #expect(
    scene.log.lines("gateway_link_signed_in") == [
      ["node_id": "\(Fleet.linux)", "serves_until": "none", "replaced": "false", "development": "true"]
    ])
  #expect(link.channel.isActive)
}

/// Each way a sign-in is refused: each check in turn, the clock, the roster, the cap on verifications.
enum SignInRefusal: String, CaseIterable, Sendable {
  case wrongKey, replayed, staleEpoch, newerRoster, notServing, clockRefusing, noRoster, verificationBusy
}

/// A refused sign-in is answered with its status and Problem, as the API would answer it, and its link closed with
/// `1008`: counted by its reason, logged, and nothing held.
@Test(.timeLimit(.minutes(1)), arguments: SignInRefusal.allCases)
func aRefusedSignInIsAnsweredWithItsProblemAndClosed(refusal: SignInRefusal) async throws {
  let scene = try LinkScene(
    published: refusal != .noRoster, clockAheadOfMark: refusal == .clockRefusing ? 600 : 0,
    verifications: refusal == .verificationBusy
      ? VerificationSlots(maximum: 0, elapsed: { .zero }, metrics: .forTests(), logger: Logger(label: "test"))
      : nil)
  var object = try scene.signIn()
  switch refusal {
  case .wrongKey: object = try scene.signIn(key: scene.coordinator.fleet.key(Fleet.mac))
  case .replayed:
    let first = try await scene.link()
    try await first.send(.signIn(object))
    #expect(try await first.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  case .staleEpoch:
    try scene.scene.adopt { $0.epoch += 1 }
  case .newerRoster: object = try scene.signIn(rosterVersion: 99)
  case .notServing: object = try scene.signIn(by: Fleet.mac)
  case .clockRefusing, .noRoster, .verificationBusy: break
  }
  let expected: (status: UInt16, reason: String) =
    switch refusal {
    case .wrongKey: (401, "invalid_signature")
    case .replayed: (409, "replayed")
    case .staleEpoch: (403, "stale_epoch")
    case .newerRoster: (503, "roster_stale")
    case .notServing: (403, "permission_not_granted")
    case .clockRefusing: (503, try #require(scene.coordinator.clockGuard.status.state.refusalReason))
    case .noRoster: (503, "roster_unavailable")
    case .verificationBusy: (503, "verification_busy")
    }
  let link = try await scene.link()
  try await link.send(.signIn(object))
  guard case .signInAnswer(let reply) = try await link.next() else {
    Issue.record("the sign-in was not answered")
    return
  }
  #expect(reply.status == expected.status)
  #expect(try JSONDecoder().decode(Problem.self, from: reply.body).reason == expected.reason)
  #expect(try await link.closeCode() == 1008)
  #expect(scene.signIns(.refused) == 1)
  #expect(
    scene.metrics.value(MetricCatalog.gatewayLinkSignInRefusalsTotal, ["reason": expected.reason]) == 1)
  #expect(
    scene.log.lines("gateway_link_sign_in_refused") == [["reason": "\(expected.reason)", "suppressed": "0"]])
  if refusal == .replayed {
    #expect(scene.heldLinks == 1)
  } else {
    #expect(scene.links.link(for: Fleet.linux) == nil)
    #expect(scene.heldLinks == nil)
  }
}

/// A roster adopted while a sign-in is checked under the one held before is the one its link is held under: one that
/// no longer lets the gateway serve, or gives it a new key, refuses the sign-in and closes the link with `1008`, and
/// one that still lets it serve holds the link until the second it now gives.
@Test(.timeLimit(.minutes(1)), arguments: ["revoked", "rotated", "still serving"])
func aRosterAdoptedDuringTheSignInIsTheOneTheLinkIsHeldUnder(change: String) async throws {
  let rotated = try SoftwareCompositeSigningKey().publicKey.rawRepresentation
  let scene = try LinkScene(adoptingDuringSignIn: { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      switch change {
      case "revoked": document.identities[index].status = .revoked
      case "rotated": document.identities[index].identityKey.publicKey = rotated
      default:
        document.identities[index].bindings = [
          RoleBinding(role: "model-gateway", scope: nil, expires: Fleet.start + 60)
        ]
      }
    }
  })
  let link = try await scene.link()
  try await link.send(.signIn(try scene.signIn()))
  guard case .signInAnswer(let reply) = try await link.next() else {
    Issue.record("the sign-in was not answered")
    return
  }
  if change == "still serving" {
    #expect(reply == LinkReply(status: 200, body: Data()))
    #expect(scene.links.link(for: Fleet.linux) === link.handle)
    #expect(scene.log.lines("gateway_link_signed_in").first?["serves_until"] == "\(Fleet.start + 60)")
    return
  }
  let expected: (status: UInt16, reason: String) =
    change == "revoked" ? (403, "signer_not_active") : (401, "invalid_signature")
  #expect(reply.status == expected.status)
  #expect(try JSONDecoder().decode(Problem.self, from: reply.body).reason == expected.reason)
  #expect(try await link.closeCode() == 1008)
  #expect(scene.links.link(for: Fleet.linux) == nil)
  #expect(scene.signIns(.refused) == 1 && scene.signIns(.accepted) == nil)
}

/// Anyone can send a sign-in, so each reason's refusals are logged at most once a minute, each still counted.
@Test(.timeLimit(.minutes(1))) func refusedSignInsAreLoggedOncePerWindow() async throws {
  let scene = try LinkScene()
  for _ in 0..<3 {
    let link = try await scene.link()
    try await link.send(.signIn(try scene.signIn(key: scene.coordinator.fleet.key(Fleet.mac))))
    _ = try await link.next()
    #expect(try await link.closeCode() == 1008)
  }
  #expect(scene.signIns(.refused) == 3)
  #expect(scene.log.lines("gateway_link_sign_in_refused").count == 1)
  #expect(scene.log.lines("gateway_link_closed").count == 1)
}

/// A link that closes while its sign-in is checked holds nothing, though the sign-in passed; it counts as neither
/// accepted nor refused.
@Test(.timeLimit(.minutes(1))) func aLinkClosedDuringItsSignInHoldsNothing() async throws {
  let scene = try LinkScene()
  let gate = SignInGate()
  let checked = Mutex(false)
  let link = try await scene.link(before: { await gate.wait() }, after: { checked.withLock { $0 = true } })
  try await link.send(.signIn(try scene.signIn()))
  try await link.send(frame(.connectionClose, [0x03, 0xE8]))
  #expect(try await link.closeCode() == 1000)
  gate.open()
  try await eventually { checked.withLock { $0 } }
  #expect(scene.log.lines("gateway_link_signed_in").isEmpty)
  #expect(scene.links.link(for: Fleet.linux) == nil)
  #expect(scene.heldLinks == nil)
  #expect(scene.signIns(.accepted) == nil && scene.signIns(.refused) == nil)
}

// MARK: One link per gateway

/// A later sign-in replaces the link held: the old one is closed with `1000`, its exchanges in flight come to nothing,
/// and the gateway's routed sessions survive it, each later end told on the new link.
@Test(.timeLimit(.minutes(1))) func aLaterSignInReplacesTheLinkAndTheSessionsSurvive() async throws {
  let scene = try LinkScene()
  let sessionID = try scene.forwardedHello(requestID: 7)
  let old = try await scene.signedIn()
  let inFlight = old.handle.exchange(.frame(Data([1])))
  _ = try await old.next()
  let new = try await scene.signedIn()
  #expect(try await old.closeCode() == 1000)
  #expect(try await inFlight.get() == .abandoned)
  #expect(scene.links.link(for: Fleet.linux) === new.handle)
  #expect(scene.heldLinks == 1)
  #expect(scene.log.lines("gateway_link_signed_in").map { $0["replaced"] } == ["false", "true"])
  #expect(scene.log.lines("gateway_link_closed").last?["reason"] == "replaced")

  scene.store.closeAll(.clockReset)
  #expect(
    try await new.next()
      == .ended(requestID: 7, sessionID: sessionID.bytes, reason: LinkEndReason.clockReset.rawValue))
}

/// The close of a replaced link carries the text `replaced` after its code, so a dialer can tell two processes signing in
/// as one identity; the close of the link that replaced it carries no text.
@Test(.timeLimit(.minutes(1))) func theCloseOfAReplacedLinkCarriesTheTextReplaced() async throws {
  let scene = try LinkScene()
  let old = try await scene.signedIn()
  let new = try await scene.signedIn()
  let payload = try await old.closePayload()
  #expect(payload.code == 1000)
  #expect(payload.text == "replaced")
  new.handle.close(.refused, reason: "test")
  let other = try await new.closePayload()
  #expect(other.code == 1008)
  #expect(other.text.isEmpty)
}

/// Two sign-ins for one gateway at once leave one link held, the other closed as replaced.
@Test(.timeLimit(.minutes(1))) func twoSignInsAtOnceLeaveOneLinkHeld() async throws {
  let scene = try LinkScene()
  let first = try await scene.link()
  let second = try await scene.link()
  let objects = (try scene.signIn(), try scene.signIn())
  async let one: Void = first.send(.signIn(objects.0))
  async let two: Void = second.send(.signIn(objects.1))
  _ = try await (one, two)
  try await eventually { scene.signIns(.accepted) == 2 }
  let held = try #require(scene.links.link(for: Fleet.linux))
  let (winner, loser) = held === first.handle ? (first, second) : (second, first)
  #expect(held === winner.handle)
  #expect(try await winner.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  #expect(try await loser.closeCodeAfterAnyAnswer() == 1000)
  #expect(winner.channel.isActive)
  #expect(scene.heldLinks == 1)
}

/// A held link that closes is let go.
@Test(.timeLimit(.minutes(1))) func aHeldLinkThatClosesIsLetGo() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  try await link.send(frame(.connectionClose, [0x03, 0xE8]))
  #expect(try await link.closeCode() == 1000)
  try await eventually { scene.links.link(for: Fleet.linux) == nil }
  #expect(scene.heldLinks == 0)
  #expect(scene.log.lines("gateway_link_closed").map { $0["node_id"] } == ["\(Fleet.linux)"])
}

// MARK: Checked again

/// A roster that no longer lets the gateway serve ends its routed sessions, each told as `roster_changed` on its link,
/// then closes the link with `1008`, for the recheck's reason. Each session ends for its own: taking the binding away
/// changed the gateway's roster entry.
@Test(.timeLimit(.minutes(1))) func aRosterThatTakesTheServingAwayClosesTheLink() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let sessionID = try scene.forwardedHello(requestID: 3)
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = []
    }
  }
  scene.recheck()
  #expect(
    try await link.next()
      == .ended(requestID: 3, sessionID: sessionID.bytes, reason: LinkEndReason.rosterChanged.rawValue))
  #expect(try await link.closeCode() == 1008)
  #expect(scene.log.closeReasons == ["roster_entry_changed"])
  #expect(scene.log.lines("gateway_link_closed").last?["reason"] == "permission_not_granted")
  #expect(scene.links.link(for: Fleet.linux) == nil)
  #expect(scene.heldLinks == 0)
}

/// A roster that gives the gateway a new identity key closes the link signed in with the old one, ending its routed
/// sessions as its entry changed.
@Test(.timeLimit(.minutes(1))) func aRotatedIdentityKeyClosesTheLink() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let sessionID = try scene.forwardedHello(requestID: 4)
  let rotated = try SoftwareCompositeSigningKey()
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  scene.recheck()
  #expect(
    try await link.next()
      == .ended(requestID: 4, sessionID: sessionID.bytes, reason: LinkEndReason.rosterChanged.rawValue))
  #expect(try await link.closeCode() == 1008)
  #expect(scene.log.closeReasons == ["roster_entry_changed"])
  #expect(scene.log.lines("gateway_link_closed").last?["reason"] == "identity_key_changed")
}

/// A link closed as the roster gave its gateway a new identity key ends only the routed sessions opened under the old
/// entry: one opened under the new entry before the gateway signs in with the new key goes on, to be answered over the
/// link that key signs in.
@Test(.timeLimit(.minutes(1))) func aRotatedKeysRecheckEndsOnlyTheSessionsUnderTheOldEntry() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let old = try scene.forwardedHello(requestID: 4)
  let rotated = try SoftwareCompositeSigningKey()
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  let new = try scene.forwardedHello(requestID: 5)
  scene.recheck()
  #expect(
    try await link.next()
      == .ended(requestID: 4, sessionID: old.bytes, reason: LinkEndReason.rosterChanged.rawValue))
  #expect(try await link.closeCode() == 1008)
  #expect(scene.log.closeReasons == ["roster_entry_changed"])
  #expect(scene.store.routedAccepted(new))
}

/// A gateway given a new identity key has its routed sessions to the old one ended by the roster's adoption, as its
/// entry changed, whether its old link is held, was dropped, or was replaced by a sign-in with the new key first:
/// each told on the link held then. They are ended once, and the link signed in with the new key is kept.
@Test(.timeLimit(.minutes(1)), arguments: ["link held", "after a drop", "sign-in first"])
func aRotatedKeyEndsTheSessionsToTheOldOneHoweverTheLinkStands(order: String) async throws {
  let scene = try LinkScene()
  let old = try await scene.signedIn()
  let sessionID = try scene.forwardedHello(requestID: 4)
  if order == "after a drop" {
    try await old.send(frame(.connectionClose, [0x03, 0xE8]))
    #expect(try await old.closeCode() == 1000)
    try await eventually { scene.links.link(for: Fleet.linux) == nil }
  }
  let rotated = try SoftwareCompositeSigningKey()
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  let ended = LinkMessage.ended(
    requestID: 4, sessionID: sessionID.bytes, reason: LinkEndReason.rosterChanged.rawValue)
  let new = try await scene.link()
  if order == "sign-in first" {
    try await new.send(.signIn(try scene.signIn(key: rotated)))
    #expect(try await new.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
    #expect(try await old.closeCode() == 1000)
    scene.adopted()
    #expect(try await new.next() == ended)
  } else {
    scene.adopted()
    if order == "link held" {
      #expect(try await old.next() == ended)
      #expect(try await old.closeCode() == 1008)
    }
    try await new.send(.signIn(try scene.signIn(key: rotated)))
    #expect(try await new.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  }
  scene.adopted()
  #expect(try await new.nothingWritten())
  #expect(scene.links.link(for: Fleet.linux) === new.handle)
  #expect(scene.log.closeReasons == ["roster_entry_changed"])
}

/// A gateway that holds no link has its routed sessions ended by the adoption of a roster that takes its serving
/// away, so none survives to a later grant and a sign-in with a new key; one whose serving lapses has them ended by
/// the sweep after.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func aGatewayWithNoLinkHasItsRoutedSessionsEndedOnceItMayNoLongerServe(lapses: Bool) async throws {
  let scene = try LinkScene(servingUntil: lapses ? Fleet.start + 10 : nil)
  let old = try await scene.signedIn()
  _ = try scene.forwardedHello(requestID: 4)
  try await old.send(frame(.connectionClose, [0x03, 0xE8]))
  #expect(try await old.closeCode() == 1000)
  try await eventually { scene.links.link(for: Fleet.linux) == nil }
  if lapses {
    scene.coordinator.fleet.clock.advance(by: 11)
  } else {
    try scene.scene.adopt { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.linux {
        document.identities[index].bindings = []
      }
    }
  }
  scene.adopted()
  #expect(scene.log.closeReasons == [lapses ? "responder_not_serving" : "roster_entry_changed"])
  let rotated = try SoftwareCompositeSigningKey()
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  scene.adopted()
  let new = try await scene.link()
  try await new.send(.signIn(try scene.signIn(key: rotated)))
  #expect(try await new.next() == .signInAnswer(LinkReply(status: 200, body: Data())))
  scene.adopted()
  #expect(try await new.nothingWritten())
  #expect(scene.log.closeReasons.count == 1)
}

/// A clock quarantine ends every routed session, each told to its gateway as `clock_reset`, and keeps the links: they
/// are still checked again, and a sign-in is refused while the clock refuses new work.
@Test(.timeLimit(.minutes(1))) func aQuarantineEndsTheRoutedSessionsAndKeepsTheLinks() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let sessionID = try scene.forwardedHello(requestID: 9)
  let coordinator = scene.coordinator
  let fleet = coordinator.fleet
  let logger = Logger(label: "test") { [log = scene.log] _ in log }
  let clock = CoordinatorClock(
    clockGuard: coordinator.clockGuard, alerts: alertSink(logger, metrics: scene.metrics),
    metrics: scene.metrics, logger: logger)
  // The mark run an hour ahead, then a reset that replaces it.
  clock.checkpoint()
  fleet.clock.advance(by: 3_600)
  _ = coordinator.clockGuard.status
  fleet.clock.advance(by: -3_600)
  let verified = try ClockResetVerifier(
    fleetID: Fleet.fleetID, trust: fleet.fleetTrust.rosters, clock: coordinator.clockGuard.clock
  ).verify(
    try fleet.clockReset(for: Fleet.otherMac, replaces: Fleet.start + 3_600), current: fleet.roster,
    highestEpochSeen: 1)
  try clock.apply(ClockReset(verified), as: Fleet.otherMac)
  #expect(coordinator.clockGuard.status.state == .quarantined)

  let refused = try await scene.link()
  try await refused.send(.signIn(try scene.signIn()))
  guard case .signInAnswer(let reply) = try await refused.next() else {
    Issue.record("the sign-in was not answered")
    return
  }
  #expect(reply.status == 503)
  #expect(try JSONDecoder().decode(Problem.self, from: reply.body).reason == "clock_quarantined")
  #expect(try await refused.closeCode() == 1008)

  scene.recheck()
  #expect(try await link.nothingWritten())
  await clock.carryOutQuarantine(queue: coordinator.queue, sessions: scene.store)
  #expect(
    try await link.next()
      == .ended(requestID: 9, sessionID: sessionID.bytes, reason: LinkEndReason.clockReset.rawValue))
  #expect(scene.log.closeReasons == ["clock_reset"])
  #expect(scene.links.link(for: Fleet.linux) === link.handle)
  #expect(link.channel.isActive)
}

/// A roster that still lets the gateway serve keeps its link and its sessions, whatever else it changes, a new epoch
/// included.
@Test(.timeLimit(.minutes(1))) func aRosterThatStillLetsTheGatewayServeKeepsTheLink() async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  _ = try scene.forwardedHello(requestID: 5)
  try scene.scene.adopt { $0.epoch += 1 }
  scene.recheck()
  #expect(try await link.nothingWritten())
  #expect(scene.links.link(for: Fleet.linux) === link.handle)
  #expect(scene.log.closeReasons.isEmpty)
}

/// A check of the links against a roster replaced while it ran sets no serving time from it: the check against the
/// newer roster, which follows its adoption, does.
@Test(.timeLimit(.minutes(1))) func aCheckAgainstARosterReplacedMeanwhileMovesNoLapse() async throws {
  let scene = try LinkScene(servingUntil: Fleet.start + 60)
  let link = try await scene.signedIn()
  func binding(expiring: Int64) -> @Sendable (inout RosterDocument) -> Void {
    { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.linux {
        document.identities[index].bindings = [
          RoleBinding(role: "model-gateway", scope: nil, expires: expiring)
        ]
      }
    }
  }
  try scene.scene.adopt(binding(expiring: Fleet.start + 30))
  scene.adoptingOnTheLinksRead.set(binding(expiring: Fleet.start + 60))
  scene.recheck()
  // A ping asked every 19 s keeps the link from going silent; the lapse the older roster gave would pass at 31 s.
  for (id, seconds) in [(1, 19), (2, 12), (3, 19)] as [(UInt64, Int64)] {
    await link.advance(by: seconds)
    #expect(link.reports.lapsed == 0)
    try await link.send(.ping(requestID: id, .ask))
    #expect(try await link.next() == .ping(requestID: id, .echo))
  }
  await link.advance(by: 11)
  try await eventually { link.reports.lapsed == 1 }
}

/// Once the gateway's binding has expired, its link is checked again and closed with `1008`, its sessions ended; it
/// is not checked before. The session's pending wait outlasts the test.
@Test(.timeLimit(.minutes(1))) func aLinkIsClosedOnceItsSignersServingLapses() async throws {
  var sessions = SessionSettings()
  sessions.pendingSeconds = 120
  let scene = try LinkScene(servingUntil: Fleet.start + 30, sessions: sessions)
  let link = try await scene.signedIn()
  let sessionID = try scene.forwardedHello(requestID: 6)
  #expect(scene.log.lines("gateway_link_signed_in").first?["serves_until"] == "\(Fleet.start + 30)")
  try await link.send(.ping(requestID: 1, .ask))
  #expect(try await link.next() == .ping(requestID: 1, .echo))
  await link.advance(by: 19)
  try await link.send(.ping(requestID: 2, .echo))
  await link.advance(by: 11)
  #expect(link.reports.lapsed == 0)
  scene.coordinator.fleet.clock.advance(by: 31)
  await link.advance(by: 1)
  try await eventually { link.reports.lapsed == 1 }
  #expect(
    try await link.next()
      == .ended(requestID: 6, sessionID: sessionID.bytes, reason: LinkEndReason.rosterChanged.rawValue))
  #expect(try await link.closeCode() == 1008)
  #expect(scene.log.lines("gateway_link_closed").last?["reason"] == "binding_expired")
  #expect(scene.log.closeReasons == ["responder_not_serving"])
}

// MARK: Forwarding

/// A frame written on a link that stays up, whose answer does not come within `link_exchange_seconds`, may have opened
/// at the gateway: its session ends as `answer_lost`, told to the gateway in an `ended`, and the frame, and any later
/// one of the session, is answered `session_unknown`. The answer that comes later is counted and ignored.
@Test(.timeLimit(.minutes(1))) func aFrameWhoseAnswerExpiresEndsItsSessionAsAnswerLost() async throws {
  let routed = try await RoutedOverLink(exchangeSeconds: 30)
  try await routed.open()
  let request = junk(.request, routed.id, counter: 1)
  let (answer, requestID) = try await routed.forward(request)
  await routed.link.advance(by: 30)
  #expect(try await refusal(of: answer) == "session_unknown")
  #expect(
    try await routed.link.nextPastPings()
      == .ended(
        requestID: routed.helloID, sessionID: routed.id.bytes, reason: LinkEndReason.answerLost.rawValue))
  #expect(routed.closes == [["answer_lost", nil]])
  let metrics = routed.scene.metrics
  #expect(metrics.value(MetricCatalog.routedFramesTotal, ["result": "answer_lost"]) == 1)
  #expect(metrics.value(MetricCatalog.routedSessionsActive) == 0)
  try await routed.link.send(
    .answer(requestID: requestID, LinkReply(status: 200, body: junk(.response, routed.id, counter: 0))))
  try await eventually { metrics.value(MetricCatalog.linkLateAnswersTotal) == 1 }
  #expect(try await refusal(of: request, through: routed) == "session_unknown")
  #expect(try await routed.link.nothingWritten())
}

/// A link replaced by a newer sign-in ends each routed session with a frame written on it and unanswered, as
/// `link_closed`, telling neither link, as the gateway ends its own as the link drops (docs/spec/link.md, "Link
/// drops"); the frame is answered `session_unknown`.
@Test(.timeLimit(.minutes(1))) func aReplacedLinkEndsTheSessionsWithAFrameUnansweredOnIt() async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let (answer, _) = try await routed.forward(junk(.request, routed.id, counter: 1))
  let new = try await routed.scene.signedIn()
  #expect(try await routed.link.closeCode() == 1000)
  #expect(try await refusal(of: answer) == "session_unknown")
  #expect(routed.closes == [["link_closed", nil]])
  #expect(routed.scene.metrics.value(MetricCatalog.routedFramesTotal, ["result": "answer_lost"]) == 1)
  #expect(try await new.nothingWritten())
}

/// An `ended` from a held link's gateway is passed on with the gateway's id, matched by the session it names alone.
@Test(.timeLimit(.minutes(1))) func anEndedFromTheGatewayIsPassedOnWithItsSigner() async throws {
  let told = Mutex<[(String, SessionID, String)]>([])
  let link = try await TestLink(ended: { gateway, id, reason in
    told.withLock { $0.append((gateway, id, reason)) }
  })
  try await link.signIn()
  let id = Data(repeating: 4, count: SessionID.count)
  // A reason only the gateway sends, one either side may, and one no party knows yet.
  let reasons = ["frame_limit", "idle", "a_later_reason"]
  for (index, reason) in reasons.enumerated() {
    try await link.send(.ended(requestID: 77 + UInt64(index), sessionID: id, reason: reason))
  }
  try await link.send(.ping(requestID: 1, .ask))
  #expect(try await link.next() == .ping(requestID: 1, .echo))
  let passed = told.withLock { $0 }
  #expect(passed.map(\.0) == Array(repeating: Fleet.linux, count: 3))
  #expect(passed.map(\.1) == Array(repeating: SessionID(bytes: id), count: 3))
  #expect(passed.map(\.2) == reasons)
}

/// A routed session of the laptop's to the gateway, its hello forwarded over a signed-in link through a service wired
/// as the coordinator's and accepted by a model session table of the gateway's own; its finish is not yet sent.
private struct RoutedOverLink {
  let scene: LinkScene
  let link: TestLink
  let service: SessionService
  let gatewayTable: SessionStore
  let session: InitiatorSession
  let finish: Data
  /// The link request id the hello was forwarded with, which each `ended` of the session carries.
  let helloID: UInt64

  init(
    exchangeSeconds: Int64 = LinkSettings().exchangeSeconds,
    gatewaySessions: SessionSettings = SessionSettings()
  )
    async throws
  {
    let scene = try LinkScene()
    let link = try await scene.signedIn(exchangeSeconds: exchangeSeconds)
    let service = Self.service(scene)
    let roster = scene.scene.roster
    let gatewayTable = SessionStore(
      settings: gatewaySessions, clock: scene.scene.clock, signingClock: scene.scene.clock,
      roster: { roster.current }, replayStore: InMemoryReplayStore(), metrics: .forTests(),
      alerts: alertSink(Logger(label: "gateway")), logger: Logger(label: "gateway"),
      frameFreshness: JobObjects.heartbeatFreshness, service: .model)
    let gatewayIdentity = SessionIdentity(id: Fleet.linux, key: scene.scene.fleet.key(Fleet.linux))
    let initiator = try Self.initiator(scene)
    let opening = Task {
      try await service.openRouted(
        initiator.hello, as: scene.scene.identity, from: .direct, over: scene.links)
    }
    guard case .hello(let helloID, .direct, let hello) = try await link.next()
    else {
      throw SessionSceneError.unexpected("no hello")
    }
    let accept = try gatewayTable.open(hello, as: gatewayIdentity, from: .direct)
    try await link.send(.accept(requestID: helloID, LinkReply(status: 200, body: accept)))
    (session, finish) = try initiator.accept(try await value(of: opening))
    self.helloID = helloID
    (self.scene, self.link, self.service, self.gatewayTable) = (scene, link, service, gatewayTable)
  }

  var id: SessionID { session.sessionID }

  /// A session service wired as the coordinator's, over `scene`'s store and links.
  static func service(_ scene: LinkScene) -> SessionService {
    let coordinator = scene.coordinator
    let key = coordinator.fleet.key(SessionScene.coordinatorID)
    let logger = Logger(label: "test") { [log = scene.log] _ in log }
    return SessionService(
      store: scene.store,
      responder: ResponderIdentity(
        queue: coordinator.queue, loadKey: { _ in key }, clock: coordinator.clockGuard.clock, logger: logger,
        failureLogWindow: SessionSettings().refusalAlertWindowSeconds),
      handlers: RecordedHandlers(), links: scene.links, waiters: scene.waiters, logger: logger)
  }

  /// A handshake by the laptop toward the gateway for the model service.
  static func initiator(_ scene: LinkScene) throws -> SessionInitiator {
    let trust = try scene.scene.current
    return try SessionInitiator(
      identity: SessionIdentity(id: Fleet.laptop, key: scene.scene.fleet.key(Fleet.laptop)),
      responder: Fleet.linux,
      service: .model, roster: trust.roster, highestEpochSeen: trust.highestEpochSeen,
      clock: scene.scene.clock)
  }

  /// Forwards `frame` through the service, returning the task its initiator waits in and the frame's link request id.
  func forward(_ frame: Data) async throws -> (answer: Task<Data?, any Error>, requestID: UInt64) {
    let (service, links) = (service, scene.links)
    let answer = Task { try await service.exchangeRouted(frame, from: .direct, over: links) }
    guard case .frame(let requestID, let forwarded) = try await link.nextPastPings(), forwarded == frame
    else {
      throw SessionSceneError.unexpected("no frame")
    }
    return (answer, requestID)
  }

  /// Sends the finish, which the gateway's table opens and acknowledges.
  func open() async throws {
    let (answer, requestID) = try await forward(finish)
    guard case .opened = try gatewayTable.receive(finish, from: .direct) else {
      throw SessionSceneError.unexpected("the finish did not open")
    }
    try await link.send(.answer(requestID: requestID, LinkReply(status: 204, body: Data())))
    _ = try await value(of: answer)
  }

  /// The `session_closed` lines logged, as (reason, responder_reason).
  var closes: [[String?]] {
    scene.log.lines("session_closed").map {
      [$0["reason"]?.description, $0["responder_reason"]?.description]
    }
  }
}

/// The reason of the Problem `answer` was answered with, or nil for a frame or none.
private func refusal(of answer: Task<Data?, any Error>) async throws -> String? {
  do {
    _ = try await value(of: answer)
    return nil
  } catch let problem as APIProblem {
    return problem.reason
  }
}

/// The reason of the Problem `frame`, forwarded through `routed`'s service, is answered with.
private func refusal(of frame: Data, through routed: RoutedOverLink) async throws -> String? {
  let (service, links) = (routed.service, routed.scene.links)
  return try await refusal(of: Task { try await service.exchangeRouted(frame, from: .direct, over: links) })
}

/// The gateway's close answering a request ends the coordinator's copy of the session at once, as `responder_ended`
/// with `closed`, and is passed back; the gateway's `ended` after it finds the session ended and changes nothing. The
/// gateway is told nothing back.
@Test(.timeLimit(.minutes(1))) func aGatewaysCloseEndsTheCoordinatorsCopyBeforeItsEnded() async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let (answer, requestID) = try await routed.forward(junk(.request, routed.id, counter: 1))
  let close = junk(.close, routed.id, counter: 0)
  try await routed.link.send(.answer(requestID: requestID, LinkReply(status: 200, body: close)))
  #expect(try await value(of: answer) == close)
  try await routed.link.send(
    .ended(requestID: 1, sessionID: routed.id.bytes, reason: LinkEndReason.idle.rawValue))
  try await routed.link.send(.ping(requestID: 1, .ask))
  #expect(try await routed.link.next() == .ping(requestID: 1, .echo))
  #expect(routed.closes == [["responder_ended", "closed"]])
  #expect(routed.scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  #expect(try await routed.link.nothingWritten())
  #expect(try await refusal(of: junk(.request, routed.id, counter: 2), through: routed) == "session_unknown")
}

/// An answer whose waiter went on before the gateway's `ended` was read, but which the `ended` settled first, is
/// still passed back: the gateway's close, or its `session_unknown`, ends the session once, as the `ended` did.
@Test(.timeLimit(.minutes(1)), arguments: ["close", "session_unknown"])
func anAnswerSettledAfterItsSessionsEndedIsPassedBackAndEndsNothingMore(reply kind: String) async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let store = routed.scene.store
  let admitted = try store.admitRouted(junk(.request, routed.id, counter: 1), from: .direct)
  #expect(store.responderEnded(routed.id, by: Fleet.linux, reason: LinkEndReason.idle.rawValue))
  let close = junk(.close, routed.id, counter: 0)
  let reply =
    kind == "close"
    ? LinkReply(status: 200, body: close)
    : LinkReply(status: 401, body: Data(#"{"reason":"session_unknown"}"#.utf8))
  do {
    #expect(try routed.service.passBack(reply, to: admitted) == close)
    #expect(kind == "close")
  } catch {
    #expect(kind == "session_unknown" && error.reason == "session_unknown")
  }
  #expect(routed.closes == [["responder_ended", "idle"]])
  #expect(!store.isOut(admitted))
}

/// The gateway's `ended` that comes before its close answers the request ends the session as it tells: the initiator
/// is answered `session_unknown` at once, and the close that follows is ignored.
@Test(.timeLimit(.minutes(1))) func aGatewaysEndedBeforeItsCloseAnswersSessionUnknownAtOnce() async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let (answer, requestID) = try await routed.forward(junk(.request, routed.id, counter: 1))
  try await routed.link.send(
    .ended(requestID: 1, sessionID: routed.id.bytes, reason: LinkEndReason.idle.rawValue))
  #expect(try await refusal(of: answer) == "session_unknown")
  let close = junk(.close, routed.id, counter: 0)
  try await routed.link.send(.answer(requestID: requestID, LinkReply(status: 200, body: close)))
  try await routed.link.send(.ping(requestID: 1, .ask))
  #expect(try await routed.link.next() == .ping(requestID: 1, .echo))
  #expect(routed.closes == [["responder_ended", "idle"]])
  #expect(try await routed.link.nothingWritten())
}

/// The gateway's `session_unknown` for a frame, as from a gateway that restarted, ends the coordinator's copy of the
/// session at once, freeing its initiator's place, and is passed back; the gateway is told nothing, and the session's
/// next frame is not forwarded.
@Test(.timeLimit(.minutes(1))) func aGatewaysSessionUnknownEndsTheCoordinatorsCopy() async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let (answer, requestID) = try await routed.forward(junk(.request, routed.id, counter: 1))
  let unknown = LinkReply(status: 401, body: Data(#"{"reason":"session_unknown"}"#.utf8))
  try await routed.link.send(.answer(requestID: requestID, unknown))
  #expect(try await refusal(of: answer) == "session_unknown")
  #expect(routed.closes == [["responder_ended", "session_unknown"]])
  #expect(routed.scene.metrics.value(MetricCatalog.routedSessionsActive) == 0)
  #expect(try await refusal(of: junk(.request, routed.id, counter: 1), through: routed) == "session_unknown")
  #expect(try await routed.link.nothingWritten())
}

/// A gateway's Problem of any other reason ends nothing at the coordinator.
@Test(.timeLimit(.minutes(1))) func aGatewaysOtherProblemEndsNothing() async throws {
  let routed = try await RoutedOverLink()
  try await routed.open()
  let (answer, requestID) = try await routed.forward(junk(.request, routed.id, counter: 1))
  let busy = LinkReply(status: 503, body: Data(#"{"reason":"verification_busy"}"#.utf8))
  try await routed.link.send(.answer(requestID: requestID, busy))
  #expect(try await refusal(of: answer) == "verification_busy")
  #expect(routed.closes.isEmpty)
  #expect(routed.scene.metrics.value(MetricCatalog.routedSessionsActive) == 1)
}

/// A 200 answering a routed hello passes back only what is laid out as a `session-accept` within the largest an accept
/// may be: anything else, junk, another signed object such as the hello itself, or a well-formed accept past that size,
/// is `responder_unavailable`, and the hello holds nothing.
@Test(.timeLimit(.minutes(1)), arguments: ["junk", "the hello", "an oversized accept"])
func aHelloAnsweredWithWhatIsNoAcceptIsUnavailable(answer: String) async throws {
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let service = RoutedOverLink.service(scene)
  let initiator = try RoutedOverLink.initiator(scene)
  let links = scene.links
  let opening = Task {
    try await service.openRouted(initiator.hello, as: scene.scene.identity, from: .direct, over: links)
  }
  guard case .hello(let helloID, .direct, let hello) = try await link.next()
  else {
    throw SessionSceneError.unexpected("no hello")
  }
  let body =
    switch answer {
    case "junk": Data("not an accept".utf8)
    case "the hello": hello
    default:
      try scene.scene.fleet.sign(
        .sessionAccept, body: Data(count: SessionService.acceptLimit), by: Fleet.linux, audience: Fleet.laptop
      )
    }
  if answer == "an oversized accept" {
    #expect(try SignedObject(parsing: body).header.objectType == .sessionAccept)
    #expect(body.count > SessionService.acceptLimit)
  }
  try await link.send(.accept(requestID: helloID, LinkReply(status: 200, body: body)))
  #expect(try await refusal(of: Task { try await value(of: opening) }) == "responder_unavailable")
  let sessionID = Transcript.sessionID(of: try SignedObject(parsing: hello))
  #expect(!scene.store.routes(junk(.finish, sessionID, counter: 0), from: .direct))
  #expect(scene.log.lines("session_refused").last?["reason"]?.description == "responder_unavailable")
  #expect(!SessionService.isAccept(Data(count: SessionService.acceptLimit + 1)))
}

/// A held link whose gateway the roster now gives another identity key forwards nothing, before its next check closes
/// it: a routed hello to the gateway is `responder_unavailable`, and nothing is written on the link.
@Test(.timeLimit(.minutes(1))) func aLinkSignedInWithAKeyTheRosterNoLongerGivesForwardsNothing() async throws
{
  let scene = try LinkScene()
  let link = try await scene.signedIn()
  let rotated = try SoftwareCompositeSigningKey()
  try scene.scene.adopt { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.linux {
      document.identities[index].identityKey.publicKey = rotated.publicKey.rawRepresentation
    }
  }
  #expect(scene.links.link(for: Fleet.linux) === link.handle)
  #expect(scene.links.forwarding(to: Fleet.linux) == nil)
  let service = RoutedOverLink.service(scene)
  let hello = try RoutedOverLink.initiator(scene).hello
  let links = scene.links
  let opening = Task {
    try await service.openRouted(hello, as: scene.scene.identity, from: .direct, over: links)
  }
  #expect(try await refusal(of: Task { try await value(of: opening) }) == "responder_unavailable")
  #expect(try await link.nothingWritten())
}

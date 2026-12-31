import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Logging
import NIOCore
import NIOWebSocket
import Synchronization
import Testing

@testable import CerebryteGateway

// The dialer (docs/spec/link.md): dialing the coordinator's address, its sign-in, what each end of a link and each
// refusal comes to, the waits between dials, the standing, and the link's alerts.

/// A composed gateway's dialer, dialing a listener of the test's own on loopback, its waits on a clock the test moves.
final class DialerScene {
  let scene: GatewayScene
  let gateway: ComposedGateway
  let listener: FakeListener
  let clock = ManualSleepClock()
  let refreshes = Tally()
  let dialer: LinkDialer
  private let task = Mutex<Task<Void, Never>?>(nil)

  /// - Parameter refresh: what reading the roster again does, once counted.
  init(
    settings: GatewaySettings = DialerScene.settings,
    answer: FakeListener.Answer = .upgrade(subprotocol: Link.subprotocol),
    timings: DialedLinkTimings = DialedLinkTimings(), receiveBuffer: Int32? = nil,
    refresh: @escaping @Sendable (ComposedGateway) -> Void = { _ in }
  ) async throws {
    scene = try GatewayScene()
    let gateway = try scene.gateway(on: try scene.enrolled(), settings: settings)
    self.gateway = gateway
    listener = try await FakeListener(answer: answer, receiveBuffer: receiveBuffer)
    let refreshes = refreshes
    dialer = LinkDialer(
      gateway: gateway.gateway, target: LinkTarget(host: "127.0.0.1", port: listener.port),
      settings: settings,
      alerts: AlertSink(
        metrics: gateway.metrics, clock: gateway.gateway.clock.clockGuard.clock, logger: scene.log.logger),
      logger: scene.log.logger, timer: LinkTimer(clock),
      refreshRoster: {
        refresh(gateway)
        refreshes.add()
      }, random: { 1 }, timings: timings)
  }

  /// The settings the scenes dial with: `model_link_down` far enough off that its wait does not end in a test, so
  /// the clock's sleepers are that wait's and the dialer's.
  static var settings: GatewaySettings {
    var settings = GatewaySettings()
    settings.linkDownAlertSeconds = GatewaySettings.linkDownAlertRange.upperBound
    return settings
  }

  var log: CapturedLog { scene.log }
  var metrics: MetricRegistry { gateway.metrics }

  func start() {
    let dialer = dialer
    task.withLock { $0 = Task { await dialer.run() } }
  }

  /// Cancels the dialer and waits for it to return, then closes the listener.
  func stop() async throws {
    let task = try #require(task.withLock { $0 })
    task.cancel()
    _ = try await value(of: Task { await task.value })
    try await listener.close()
  }

  /// The metadata of line `message`'s `count`th logging, waited for: the line logged each time, not an alert raised
  /// under the same token.
  func line(_ message: String, _ count: Int = 1) async throws -> Logger.Metadata {
    func lines() -> [Logger.Metadata] { log.entries(message).map(\.metadata).filter { $0["alert"] == nil } }
    try await eventually { lines().count >= count }
    return lines()[count - 1]
  }

  /// Waits until the dialer waits before its next dial, beside `model_link_down`'s wait.
  func waiting() async throws { try await eventually { clock.sleeperCount == 2 } }

  /// How often `alert` was raised.
  func raised(_ alert: AlertLabel) -> Double {
    metrics.value(MetricCatalog.alertsTotal, ["alert": alert.rawValue]) ?? 0
  }
}

private func problem(_ reason: String) throws -> Data {
  try JSONEncoder().encode(Components.Schemas.Problem(reason: reason))
}

/// The dialer upgrades on the link's path, naming its subprotocol and the coordinator's address, then signs in with a
/// sign-in signed for the link, which the coordinator's checks take; at shutdown it closes the link with `1000`.
@Test(.timeLimit(.minutes(1))) func theDialerSignsInOverTheUpgradeAndClosesWith1000AtShutdown() async throws {
  let dialer = try await DialerScene()
  dialer.start()
  let link = try await dialer.listener.next()
  let signIn = try await link.answerSignIn()
  let metadata = try await dialer.line("model_link_signed_in")
  #expect(metadata["coordinator"] == "127.0.0.1:\(dialer.listener.port)")
  #expect(metadata["roster_version"] == "2")
  #expect(dialer.metrics.value(MetricCatalog.modelLinkUp) == 1)
  #expect(dialer.metrics.value(MetricCatalog.modelLinkDialsTotal, ["result": "signed_in"]) == 1)
  let head = try #require(dialer.listener.requests.first)
  let lines = head.components(separatedBy: "\r\n")
  #expect(lines.first == "GET /gateway/link HTTP/1.1")
  let headers = Dictionary(
    lines.dropFirst().compactMap { line -> (String, String)? in
      guard let colon = line.firstIndex(of: ":") else { return nil }
      return (
        line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      )
    }, uniquingKeysWith: { first, _ in first })
  #expect(headers["host"] == "127.0.0.1:\(dialer.listener.port)")
  #expect(headers["sec-websocket-protocol"] == Link.subprotocol)
  #expect(headers["upgrade"]?.lowercased() == "websocket")
  #expect(headers["connection"]?.lowercased().contains("upgrade") == true)
  #expect(headers["sec-websocket-version"] == "13")
  #expect(headers["sec-websocket-key"]?.isEmpty == false)
  #expect(headers["content-length"] ?? "0" == "0" && headers["transfer-encoding"] == nil)
  let scene = dialer.scene
  let verifier = GatewaySignInVerifier(clock: scene.clock, replayStore: InMemoryReplayStore())
  let checked = try verifier.check(
    signIn, current: scene.roster, highestEpochSeen: scene.roster.document.epoch)
  #expect(try verifier.commit(checked).signer == GatewayScene.gateway)
  try await dialer.stop()
  #expect(try await link.closeCode() == 1000)
  #expect(dialer.metrics.value(MetricCatalog.modelLinkUp) == 0)
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkClosesTotal, ["code": "1000", "sent_by": "dialer"]) == 1)
}

/// The dialer's sign-in: signed now with the identity key alone, under the held roster's version and highest epoch,
/// for the coordinator, with the longest lifetime and the model service, and new for each dial.
@Test(.timeLimit(.minutes(1))) func eachDialSignsANewSignIn() async throws {
  let dialer = try await DialerScene()
  dialer.start()
  let first = try await dialer.listener.next()
  let signIn = try await first.answerSignIn(LinkReply(status: 503, body: try problem("verification_busy")))
  try await first.close(1008)
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(1))
  let again = try await dialer.listener.next().answerSignIn()
  #expect(again != signIn)
  let object = try SignedObject(parsing: signIn)
  let header = object.header
  let held = dialer.gateway.roster.held
  #expect(header.objectType == ObjectType.gatewaySignIn)
  #expect(header.signer == SignerReference.rosterKey(GatewayScene.gateway) && header.presenceSigner == nil)
  #expect(object.signatures.count == 1)
  #expect(header.audience == GatewaySignIn.audience)
  #expect(header.expiresAt - header.issuedAt == GatewaySignIn.maximumLifetime)
  #expect(header.issuedAt == dialer.scene.clock.unixSeconds)
  #expect(header.epoch == held.highestEpochSeen && header.epoch > 0)
  #expect(header.rosterVersion == held.head.rosterVersion)
  #expect(header.fleetID == held.head.document.fleetID)
  #expect(
    try JSONDecoder().decode(GatewaySignIn.Body.self, from: object.body)
      == GatewaySignIn.Body(service: "model"))
  #expect(signIn.count + LinkMessage.headerCount <= LinkMessage.headerCount + GatewaySignIn.maximumCount)
  try await dialer.stop()
}

/// A `101` that names another subprotocol, or none, is closed with no sign-in sent, and dialed again at the slow
/// tier; so is a coordinator that answers other than `101`.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (FakeListener.Answer.upgrade(subprotocol: nil), "subprotocol_mismatch"),
    (.upgrade(subprotocol: "cerebryte-link.v2"), "subprotocol_mismatch"),
    (.status(404), "not_upgraded"),
  ])
func aDialThatDoesNotUpgradeToTheLinkWaitsAtTheSlowTier(answer: FakeListener.Answer, reason: String)
  async throws
{
  let dialer = try await DialerScene(answer: answer)
  dialer.start()
  let metadata = try await dialer.line("model_link_dial_failed")
  #expect(metadata["reason"]?.description == reason)
  #expect(metadata["tier"] == "slow" && metadata["retry_in_seconds"] == "60")
  #expect(dialer.metrics.value(MetricCatalog.modelLinkDialsTotal, ["result": "\(reason)"]) == 1)
  if case .upgrade = answer {
    #expect(try await dialer.listener.next().nextFrame() == nil)
  }
  dialer.listener.answer = .upgrade(subprotocol: Link.subprotocol)
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(59))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.listener.requests.count == 1)
  dialer.clock.advance(by: .seconds(1))
  try await dialer.listener.next().answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  #expect(dialer.listener.requests.count == 2)
  try await dialer.stop()
}

/// The coordinator's address as the link dials it: an IPv6 literal without its brackets, the port 80 when it names
/// none, and the upgrade's `Host` with both.
@Test(.timeLimit(.minutes(1))) func theCoordinatorsAddressIsDialedAsItNamesIt() throws {
  let ipv6 = LinkTarget(try CoordinatorAddress("http://[2001:db8::10]:23732"))
  #expect(ipv6 == LinkTarget(host: "2001:db8::10", port: 23732))
  #expect(ipv6.authority == "[2001:db8::10]:23732")
  let ipv4 = LinkTarget(try CoordinatorAddress("http://192.0.2.10"))
  #expect(ipv4 == LinkTarget(host: "192.0.2.10", port: 80))
  #expect(ipv4.authority == "192.0.2.10:80")
  #expect(LinkDialing.upgradeHead(ipv6).headers["host"] == ["[2001:db8::10]:23732"])
}

/// The backoff's waits: the normal tier from the shortest wait up to a bound doubling with each failure to the
/// longest, the slow tier from half the longest to all of it, the stopped tier from half the stopped wait to all of
/// it, and back to the start once reset.
@Test(.timeLimit(.minutes(1))) func theBackoffsTiers() {
  var settings = GatewaySettings()
  settings.linkRetryInitialSeconds = 2
  settings.linkRetryMaxSeconds = 20
  settings.linkRetryStoppedSeconds = 300
  var backoff = LinkBackoff(settings)
  #expect(backoff.next(.stopped) { 0 } == .seconds(150) && backoff.next(.stopped) { 1 } == .seconds(300))
  for _ in 0..<1_000 {
    let wait = backoff.next(.stopped) { Double.random(in: 0..<1) }
    #expect(wait >= .seconds(150) && wait < .seconds(300))
  }
  backoff.reset()
  #expect((0..<6).map { _ in backoff.next(.normal) { 1 } } == [2, 4, 8, 16, 20, 20].map { .seconds($0) })
  #expect(backoff.next(.normal) { 0 } == .seconds(2))
  #expect(backoff.next(.slow) { 0 } == .seconds(10) && backoff.next(.slow) { 1 } == .seconds(20))
  backoff.reset()
  #expect(backoff.next(.normal) { 1 } == .seconds(2))
  #expect(backoff.next(.normal) { 0.5 } == .seconds(3))
}

/// The wait grows while links sign in and drop at once, so two processes signing in as one identity flap slowly, and
/// starts again only after a link stayed signed in for 60 s.
@Test(.timeLimit(.minutes(1))) func theBackoffStartsAgainOnlyAfterALinkHeld60Seconds() async throws {
  let dialer = try await DialerScene()
  dialer.start()
  for (index, wait) in [1, 2, 4].enumerated() {
    let link = try await dialer.listener.next()
    try await link.answerSignIn()
    _ = try await dialer.line("model_link_signed_in", index + 1)
    try await link.close(1000, "replaced")
    let closed = try await dialer.line("model_link_closed", index + 1)
    #expect(closed["retry_in_seconds"] == "\(wait)" && closed["reason"] == "replaced")
    try await dialer.waiting()
    dialer.clock.advance(by: .seconds(Int64(wait)))
  }
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in", 4)
  dialer.clock.advance(by: LinkDialer.stableAfter)
  try await link.close(1000)
  let closed = try await dialer.line("model_link_closed", 4)
  #expect(closed["retry_in_seconds"] == "1" && closed["up_seconds"] == "60")
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkClosesTotal, ["code": "1000", "sent_by": "listener"]) == 4)
  try await dialer.stop()
}

/// One link at a time: while a link is held the dialer dials no other, however long it is held. A dialer that dials
/// again after a link it lost signs in on the same exchanges, as its sessions take one observer of their ends.
@Test(.timeLimit(.minutes(1))) func theDialerHoldsOneLinkAtATimeOnOneSetOfExchanges() async throws {
  let dialer = try await DialerScene()
  dialer.start()
  let first = try await dialer.listener.next()
  try await first.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  for _ in 0..<10 {
    dialer.clock.advance(by: .seconds(60))
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(dialer.listener.requests.count == 1)
  try await first.close(1001)
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(1))
  let second = try await dialer.listener.next()
  try await second.answerSignIn()
  _ = try await dialer.line("model_link_signed_in", 2)
  #expect(dialer.metrics.value(MetricCatalog.modelLinkDialsTotal, ["result": "signed_in"]) == 2)
  try await dialer.stop()
}

/// A refusal only a change to the gateway or its configuration mends is dialed again at the stopped tier, each
/// attempt logged `model_link_stopped`: `model_link_sign_in_refused` is raised once and fires until a sign-in passes,
/// which clears it and holds the link.
@Test(.timeLimit(.minutes(1))) func aStopClassRefusalIsDialedAgainAtTheStoppedTierUntilASignInPasses()
  async throws
{
  let dialer = try await DialerScene()
  func firing() -> Double? { dialer.metrics.value(MetricCatalog.modelLinkSignInRefusedFiring) }
  dialer.start()
  for attempt in 1...2 {
    let link = try await dialer.listener.next()
    try await link.answerSignIn(LinkReply(status: 401, body: try problem("wrong_fleet")))
    try await link.close(1008)
    let stopped = try await dialer.line("model_link_stopped", attempt)
    #expect(stopped["reason"] == "wrong_fleet" && stopped["tier"] == "stopped")
    #expect(stopped["retry_in_seconds"] == "\(GatewaySettings().linkRetryStoppedSeconds)")
    #expect(try await dialer.line("model_link_sign_in_refused", attempt)["tier"] == "stopped")
    #expect(dialer.raised(.modelLinkSignInRefused) == 1 && firing() == 1)
    try await dialer.waiting()
    dialer.clock.advance(by: .seconds(GatewaySettings().linkRetryStoppedSeconds - 1))
    try await Task.sleep(for: .milliseconds(50))
    #expect(dialer.listener.requests.count == attempt)
    dialer.clock.advance(by: .seconds(1))
  }
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_sign_in_refused_cleared")
  #expect(firing() == 0 && dialer.raised(.modelLinkSignInRefused) == 1)
  #expect(dialer.metrics.value(MetricCatalog.modelLinkUp) == 1)
  dialer.clock.advance(by: .seconds(GatewaySettings().linkRetryStoppedSeconds))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.listener.requests.count == 3)
  #expect(dialer.metrics.value(MetricCatalog.modelLinkSignInRefusalsTotal, ["reason": "wrong_fleet"]) == 2)
  try await dialer.stop()
}

/// `stale_epoch` and `replayed` are dialed again at once, once, with a new sign-in.
@Test(.timeLimit(.minutes(1)), arguments: ["stale_epoch", "replayed"])
func aRefusalTriedAgainAtOnceIsDialedWithoutWaiting(reason: String) async throws {
  let dialer = try await DialerScene()
  dialer.start()
  for _ in 0..<2 {
    let link = try await dialer.listener.next()
    try await link.answerSignIn(LinkReply(status: 403, body: try problem(reason)))
    try await link.close(1008)
  }
  let second = try await dialer.line("model_link_sign_in_refused", 2)
  #expect(try await dialer.line("model_link_sign_in_refused", 1)["retry_in_seconds"] == "0")
  #expect(second["next"] == "retry" && second["retry_in_seconds"] != "0")
  try await dialer.stop()
}

/// Every refusal is acted on by its reason: dialed again at the normal tier or the slow, at once once, or the roster
/// read again and the standing judged, or, for one only a change to the gateway mends, at the stopped tier.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("roster_unavailable", LinkDialer.Next.wait(.normal)), ("verification_busy", .wait(.normal)),
    ("roster_stale", .wait(.normal)), ("replay_store_unavailable", .wait(.normal)),
    ("clock_behind", .wait(.slow)), ("clock_unconfirmed", .wait(.slow)), ("clock_quarantined", .wait(.slow)),
    ("not_yet_valid", .wait(.slow)), ("expired", .wait(.slow)), ("stale_epoch", .again), ("replayed", .again),
    ("unknown_signer", .wait(.slow)), ("invalid_signature", .wait(.slow)),
    ("signer_not_active", .wait(.slow)),
    ("signer_expired", .wait(.slow)), ("wrong_identity_kind", .wait(.slow)),
    ("vault_node_serves", .wait(.slow)),
    ("permission_not_granted", .wait(.slow)), ("binding_expired", .wait(.slow)),
    ("a_later_reason", .wait(.slow)),
  ] + LinkDialer.stopping.sorted().map { ($0, .wait(.stopped)) })
func eachRefusalIsActedOnByItsReason(reason: String, next: LinkDialer.Next) async throws {
  let dialer = try await DialerScene()
  let end = LinkEnd(
    signedIn: false, refusal: SignInRefusal(LinkReply(status: 403, body: try problem(reason))),
    close: .listener(code: 1008, answered: 1008, replaced: false))
  #expect(await dialer.dialer.next(after: end, upFor: nil, retriedAtOnce: false).0 == next)
  let judged = [
    "unknown_signer", "invalid_signature", "signer_not_active", "signer_expired", "wrong_identity_kind",
    "vault_node_serves", "permission_not_granted", "binding_expired", "stale_epoch",
  ]
  #expect(dialer.refreshes.count == (judged.contains(reason) ? 1 : 0))
  let alerted = next == .wait(.stopped) || ["not_yet_valid", "expired"].contains(reason)
  #expect(dialer.raised(.modelLinkSignInRefused) == (alerted ? 1 : 0))
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkSignInRefusedFiring) == (next == .wait(.stopped) ? 1 : nil))
  #expect(Reason(rawValue: reason) != nil || reason == "a_later_reason")
  try await dialer.listener.close()
}

/// A refusal whose body is no Problem is dialed again at the slow tier, counted as `other`.
@Test(.timeLimit(.minutes(1))) func aRefusalWithNoProblemIsDialedAgainAtTheSlowTier() async throws {
  let dialer = try await DialerScene()
  let end = LinkEnd(signedIn: false, refusal: SignInRefusal(LinkReply(status: 502, body: Data("bad".utf8))))
  #expect(await dialer.dialer.next(after: end, upFor: nil, retriedAtOnce: false).0 == .wait(.slow))
  #expect(dialer.metrics.value(MetricCatalog.modelLinkSignInRefusalsTotal, ["reason": "other"]) == 1)
  try await dialer.listener.close()
}

/// What each end of a link comes to: a drop, a normal close, a proxy's going away and a code no endpoint may send are
/// dialed again at the normal tier; broken framing either way at the slow tier, raising `model_link_protocol_error`
/// at most once each 10 minutes; a `1008` once held reads the roster again and judges the standing.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (LinkEnd.Close.dropped, true, LinkDialer.Next.wait(.normal), false),
    (.listener(code: 1000, answered: 1000, replaced: true), true, .wait(.normal), false),
    (.listener(code: nil, answered: nil, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1001, answered: 1001, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1011, answered: 1011, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1012, answered: 1012, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1013, answered: 1013, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1014, answered: 1014, replaced: false), true, .wait(.normal), false),
    (.listener(code: 4000, answered: 4000, replaced: false), true, .wait(.normal), false),
    (.listener(code: 999, answered: 1002, replaced: false), true, .wait(.normal), false),
    (.listener(code: nil, answered: 1002, replaced: false), true, .wait(.normal), false),
    (.listener(code: 1002, answered: 1002, replaced: false), true, .wait(.slow), true),
    (.listener(code: 1003, answered: 1003, replaced: false), true, .wait(.slow), true),
    (.listener(code: 1007, answered: 1007, replaced: false), true, .wait(.slow), true),
    (.listener(code: 1009, answered: 1009, replaced: false), true, .wait(.slow), true),
    (.listener(code: 1008, answered: 1008, replaced: false), true, .wait(.slow), false),
    (.listener(code: 1008, answered: 1008, replaced: false), false, .wait(.slow), false),
    (.dialer(.normal, reason: "silent"), true, .wait(.normal), false),
    (.dialer(.normal, reason: "sign_in_unanswered"), false, .wait(.normal), false),
    (.dialer(.protocolError, reason: "protocol_error"), true, .wait(.slow), true),
    (.dialer(.tooLarge, reason: "too_large"), true, .wait(.slow), true),
    (.dialer(.textMessage, reason: "text_message"), true, .wait(.slow), true),
    (.dialer(.refused, reason: "answers_unwritten"), true, .wait(.normal), false),
    (.dialer(.normal, reason: "not_serving"), true, .park, false),
    (.dialer(.normal, reason: "shutdown"), true, .shutdown, false),
  ] as [(LinkEnd.Close, Bool, LinkDialer.Next, Bool)])
func eachEndOfALinkIsActedOn(close: LinkEnd.Close, signedIn: Bool, next: LinkDialer.Next, alerted: Bool)
  async throws
{
  let dialer = try await DialerScene()
  let end = LinkEnd(signedIn: signedIn, close: close)
  #expect(await dialer.dialer.next(after: end, upFor: nil, retriedAtOnce: false).0 == next)
  #expect(await dialer.dialer.next(after: end, upFor: nil, retriedAtOnce: false).0 == next)
  #expect(dialer.raised(.modelLinkProtocolError) == (alerted ? 1 : 0))
  let readAgain = signedIn && close == .listener(code: 1008, answered: 1008, replaced: false)
  #expect(dialer.refreshes.count == (readAgain ? 2 : 0))
  try await dialer.listener.close()
}

/// A close for answers gone unwritten is dialed again at the normal tier, and raises `model_link_protocol_error` only
/// on the third within `link_down_alert_seconds`.
@Test(.timeLimit(.minutes(1))) func answersUnwrittenAlertOnlyOnTheThirdCloseWithinTheWindow() async throws {
  var settings = DialerScene.settings
  settings.linkDownAlertSeconds = 60
  let dialer = try await DialerScene(settings: settings)
  let end = LinkEnd(signedIn: true, close: .dialer(.refused, reason: "answers_unwritten"))
  func close() async -> LinkDialer.Next {
    await dialer.dialer.next(after: end, upFor: nil, retriedAtOnce: false).0
  }
  #expect(await close() == .wait(.normal))
  dialer.clock.advance(by: .seconds(30))
  #expect(await close() == .wait(.normal))
  // The first is now past the window.
  dialer.clock.advance(by: .seconds(30))
  #expect(await close() == .wait(.normal))
  #expect(dialer.raised(.modelLinkProtocolError) == 0)
  #expect(await close() == .wait(.normal))
  #expect(dialer.raised(.modelLinkProtocolError) == 1)
  #expect(LinkDialer.unwrittenClosesAlerted == 3)
  try await dialer.listener.close()
}

/// `model_link_down` is raised once each time no link is signed in for `link_down_alert_seconds`, from the start or
/// from when the last link was lost.
@Test(.timeLimit(.minutes(1))) func theLinkDownAlertIsRaisedOnceEachOutage() async throws {
  var settings = DialerScene.settings
  settings.linkDownAlertSeconds = 60
  settings.linkRetryMaxSeconds = 600
  let dialer = try await DialerScene(settings: settings, answer: .status(404))
  dialer.start()
  _ = try await dialer.line("model_link_dial_failed")
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(59))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.raised(.modelLinkDown) == 0)
  dialer.clock.advance(by: .seconds(1))
  try await eventually { dialer.raised(.modelLinkDown) == 1 }
  dialer.listener.answer = .upgrade(subprotocol: Link.subprotocol)
  dialer.clock.advance(by: .seconds(540))
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  #expect(dialer.raised(.modelLinkDown) == 1)
  try await link.close(1000)
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(59))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.raised(.modelLinkDown) == 1)
  dialer.clock.advance(by: .seconds(1))
  try await eventually { dialer.raised(.modelLinkDown) == 2 }
  try await dialer.stop()
}

/// An outage that ends before `link_down_alert_seconds` raises no `model_link_down` at its time, nor once the link
/// holds past it.
@Test(.timeLimit(.minutes(1))) func anOutageEndedInTimeRaisesNoAlert() async throws {
  var settings = DialerScene.settings
  settings.linkDownAlertSeconds = 60
  let dialer = try await DialerScene(settings: settings)
  dialer.start()
  let first = try await dialer.listener.next()
  try await first.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  try await first.close(1000)
  try await dialer.waiting()
  dialer.clock.advance(by: .seconds(1))
  let second = try await dialer.listener.next()
  try await second.answerSignIn()
  _ = try await dialer.line("model_link_signed_in", 2)
  // Past both outages' times, the link held.
  dialer.clock.advance(by: .seconds(60))
  try await eventually { dialer.clock.sleeperCount == 0 }
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.raised(.modelLinkDown) == 0)
  // A third outage, whose wait follows the second's handling.
  dialer.listener.answer = .status(404)
  try await second.close(1000)
  try await dialer.waiting()
  #expect(dialer.raised(.modelLinkDown) == 0)
  try await dialer.stop()
}

/// An outage that begins before an earlier one's time is alerted at its own time, not at the earlier one's.
@Test(.timeLimit(.minutes(1))) func aLaterOutageIsAlertedAtItsOwnTime() async throws {
  var settings = DialerScene.settings
  settings.linkDownAlertSeconds = 60
  let dialer = try await DialerScene(settings: settings)
  dialer.start()
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  dialer.clock.advance(by: .seconds(30))
  dialer.listener.answer = .status(404)
  try await link.close(1000)
  try await dialer.waiting()
  // The first outage's time: the second is 30 s old.
  dialer.clock.advance(by: .seconds(30))
  _ = try await dialer.line("model_link_dial_failed")
  try await dialer.waiting()
  #expect(dialer.raised(.modelLinkDown) == 0)
  dialer.clock.advance(by: .seconds(30))
  try await eventually { dialer.raised(.modelLinkDown) == 1 }
  try await dialer.stop()
}

/// A standing left as the link is dialed, after its upgrade was asked and before the link is held, is acted on once it
/// is: the link is closed with `1000` and the dialer parks, until the gateway serves again.
@Test(.timeLimit(.minutes(1))) func aStandingLeftAsTheLinkIsDialedClosesItAndParks() async throws {
  let dialer = try await DialerScene()
  let linkDialer = dialer.dialer
  dialer.listener.beforeAnswer = { linkDialer.standingChanged(.notActive, 10) }
  dialer.start()
  let link = try await dialer.listener.next()
  #expect(try await link.closeCode() == 1000)
  let closed = try await dialer.line("model_link_closed")
  #expect(closed["reason"] == "not_serving" && closed["next"] == "park")
  _ = try await dialer.line("model_link_parked")
  dialer.listener.beforeAnswer = nil
  dialer.clock.advance(by: .seconds(600))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.listener.requests.count == 1)
  dialer.dialer.standingChanged(.serving, 11)
  try await dialer.listener.next().answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  try await dialer.stop()
}

/// A roster that ends the gateway's standing ends its sessions, each told to the coordinator as `roster_changed`
/// before the link closes with `1000`, `not_serving`.
@Test(.timeLimit(.minutes(1))) func leavingServingTellsEachSessionsEndBeforeTheLinkCloses() async throws {
  let dialer = try await DialerScene()
  let scene = dialer.scene
  dialer.start()
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  var sessions: [UInt64: Data] = [:]
  for (index, id) in [Fleet.phone, Fleet.laptop].enumerated() {
    let initiator = try SessionInitiator(
      identity: SessionIdentity(id: id, key: scene.fleet.key(id)), responder: GatewayScene.gateway,
      service: .model, roster: scene.roster, highestEpochSeen: scene.roster.document.epoch,
      clock: scene.clock)
    let helloID = UInt64(2 * index + 1)
    try await link.send(.hello(requestID: helloID, origin: .direct, sessionHello: initiator.hello))
    guard case .accept(helloID, let accept) = try await link.next() else { throw Undialed() }
    let (_, finish) = try initiator.accept(accept.body)
    try await link.send(.frame(requestID: helloID + 1, finish))
    #expect(try await link.next() == .answer(requestID: helloID + 1, LinkReply(status: 204, body: Data())))
    sessions[helloID] = initiator.sessionID.bytes
  }
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  _ = try dialer.gateway.roster.receive(
    DeliveredRosters(
      rosters: [worker.encoded], rosterVersion: worker.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: worker)))
  dialer.gateway.sessions.sweep()
  var told: [UInt64: Data] = [:]
  while told.count < sessions.count {
    guard case .ended(let requestID, let sessionID, "roster_changed") = try await link.next() else { break }
    told[requestID] = sessionID
  }
  #expect(told == sessions)
  #expect(try await link.closeCode() == 1000)
  #expect(try await dialer.line("model_link_closed")["reason"] == "not_serving")
  try await dialer.stop()
}

/// The next dial waits for the old link's connection to close, not only for the link to end: while a coordinator reads
/// nothing, so the dialer's close cannot be written, no dial follows; one that does finds the old connection closed.
@Test(.timeLimit(.minutes(1))) func theNextDialWaitsForTheOldConnectionToClose() async throws {
  var settings = DialerScene.settings
  settings.linkExchangesInFlight = GatewaySettings.linkExchangesInFlightRange.lowerBound
  var timings = DialedLinkTimings()
  timings.closeWait = .seconds(30)
  let dialer = try await DialerScene(settings: settings, timings: timings, receiveBuffer: 1024)
  dialer.start()
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  try await link.channel.setOption(ChannelOptions.autoRead, value: false).get()
  func refused() -> Double {
    dialer.metrics.value(MetricCatalog.modelLinkExchangeRefusalsTotal, ["reason": "unknown_origin"]) ?? 0
  }
  // Hellos of no origin, each answered at once, until the dialer, its answers unwritten, closes the link and takes no
  // more of them.
  var sent: UInt64 = 0
  var steady = 0
  while steady < 3, sent < 400_000, link.channel.isActive {
    let before = refused()
    for _ in 0..<500 {
      sent += 1
      link.channel.write(
        WebSocketFrame(fin: true, opcode: .binary, data: ByteBuffer(bytes: helloOfUnknownOrigin(sent))),
        promise: nil)
    }
    link.channel.flush()
    try await Task.sleep(for: .milliseconds(50))
    steady = refused() == before && before >= Double(RoutedExchanges.answersAtOnceUnwritten) ? steady + 1 : 0
  }
  // Long past any wait between dials.
  for _ in 0..<20 where dialer.listener.requests.count == 1 {
    dialer.clock.advance(by: .seconds(60))
    try await Task.sleep(for: .milliseconds(50))
  }
  if dialer.listener.requests.count > 1 {
    // Dialed again, as when the system's buffers took the close after all: only once the old connection closed.
    let closed = link.channel.closeFuture
    try await value(of: Task { try await closed.get() }, within: .seconds(1))
  } else {
    #expect(link.channel.isActive)
    try await link.channel.setOption(ChannelOptions.autoRead, value: true).get()
  }
  #expect(try await dialer.line("model_link_closed")["reason"] == "answers_unwritten")
  try await eventually {
    dialer.clock.advance(by: .seconds(1))
    return dialer.listener.requests.count == 2
  }
  try await dialer.listener.next().answerSignIn()
  try await dialer.stop()
}

/// A close the coordinator sends with a code no endpoint may send, or too short to hold one, is counted as `other`, and
/// the dialer's answer of `1002` beside it.
@Test(.timeLimit(.minutes(1)), arguments: [closePayload(999), [3]])
func aCloseNoEndpointMaySendIsCountedWithItsAnswer(payload: [UInt8]) async throws {
  let dialer = try await DialerScene()
  dialer.start()
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  try await link.close(payload: payload)
  #expect(try await link.closeCode() == 1002)
  let closed = try await dialer.line("model_link_closed")
  #expect(closed["code"] == (payload.count == 1 ? "other" : "999") && closed["answered"] == "1002")
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkClosesTotal, ["code": "1002", "sent_by": "dialer"]) == 1)
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkClosesTotal, ["code": "other", "sent_by": "listener"]) == 1)
  #expect(
    dialer.metrics.value(MetricCatalog.modelLinkClosesTotal, ["code": "none", "sent_by": "listener"]) == nil)
  try await dialer.stop()
}

/// The standing: leaving serving closes the link with `1000` and parks the dialer, and coming back to it dials again;
/// a change told after a later one, as two judged at once may be, is not acted on.
@Test(.timeLimit(.minutes(1))) func theDialerParksWhileNotServingAndActsOnTheLatestStandingOnly() async throws
{
  let dialer = try await DialerScene()
  dialer.dialer.standingChanged(.serving, 2)
  dialer.dialer.standingChanged(.notActive, 1)
  dialer.start()
  let first = try await dialer.listener.next()
  try await first.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  #expect(dialer.log.entries("model_link_parked").isEmpty)
  dialer.dialer.standingChanged(.notActive, 3)
  #expect(try await first.closeCode() == 1000)
  #expect(try await dialer.line("model_link_parked")["standing"] == "not_active")
  #expect(try await dialer.line("model_link_closed")["next"] == "park")
  dialer.clock.advance(by: .seconds(600))
  try await Task.sleep(for: .milliseconds(50))
  #expect(dialer.listener.requests.count == 1)
  dialer.dialer.standingChanged(.serving, 4)
  try await dialer.listener.next().answerSignIn()
  _ = try await dialer.line("model_link_signed_in", 2)
  try await dialer.stop()
}

/// A `1008` on a held link reads the roster again: one that ends the gateway's standing parks the dialer, and one
/// that gives it back dials again.
@Test(.timeLimit(.minutes(1))) func aPermissionLostParksTheDialerUntilARosterGivesItBack() async throws {
  let delivered = Mutex<[DeliveredRosters]>([])
  let dialer = try await DialerScene { gateway in
    for delivery in delivered.withLock({ $0 }) { _ = try? gateway.roster.receive(delivery) }
  }
  let scene = dialer.scene
  let worker = try scene.changingGateway(of: scene.roster) { $0.bindings = [GatewayScene.binding("worker")] }
  let serving = try scene.changingGateway(of: worker) {
    $0.bindings = [GatewayScene.binding("model-gateway")]
  }
  func delivery(_ roster: VerifiedRoster) throws -> DeliveredRosters {
    DeliveredRosters(
      rosters: [roster.encoded], rosterVersion: roster.rosterVersion,
      checkpoint: try scene.fleet.checkpoint(of: roster))
  }
  let ending = try delivery(worker)
  delivered.withLock { $0 = [ending] }
  dialer.start()
  let link = try await dialer.listener.next()
  try await link.answerSignIn()
  _ = try await dialer.line("model_link_signed_in")
  try await link.close(1008)
  #expect(try await dialer.line("model_link_closed")["next"] == "park")
  _ = try await dialer.line("model_link_parked")
  #expect(dialer.refreshes.count == 1)
  _ = try dialer.gateway.roster.receive(try delivery(serving))
  try await dialer.listener.next().answerSignIn()
  _ = try await dialer.line("model_link_signed_in", 2)
  try await dialer.stop()
}

/// A running gateway dials its link once it serves, and closes it with `1000` as it stops.
@Test(.timeLimit(.minutes(1))) func aRunningGatewayDialsItsLinkAndClosesItAsItStops() async throws {
  let scene = try GatewayScene()
  try scene.enrolled()
  let listener = try await FakeListener()
  let coordinator = FakeCoordinator(scene, chain: [scene.fleet.roster, scene.roster], checkpoint: nil)
  let routes = try GatewayScene.routes
  let (directory, clocks, logger) = (scene.directory.path, scene.clocks, scene.log.logger)
  let target = LinkTarget(host: "127.0.0.1", port: listener.port)
  let run = Task {
    try await GatewayServer.run(
      stateDirectory: directory, carrier: coordinator, serverURL: GatewayScene.serverURL, routes: routes,
      settings: GatewaySettings(), credentials: FakeCredentials([fakeCredential]), clocks: clocks,
      logger: logger,
      sleeper: ContinuousClock(), hardening: {}, link: target)
  }
  let link = try await listener.next()
  try await link.answerSignIn()
  try await eventually { !scene.log.entries("model_link_signed_in").isEmpty }
  run.cancel()
  #expect(try await link.closeCode() == 1000)
  try await value(of: run)
  #expect(scene.log.entries("gateway_stopped").count == 1)
  #expect(listener.requests.count == 1)
  try await listener.close()
}

/// The labels of the link's ends are the link's reasons, and `other` for one this gateway does not know; the close
/// codes counted are each one an endpoint may send.
@Test(.timeLimit(.minutes(1))) func theLinksLabelsAreTheLinksNames() {
  #expect(LinkEndLabel.allCases.map(\.rawValue) == LinkEndReason.allCases.map(\.rawValue) + ["other"])
  #expect(LinkEndLabel("a_later_reason") == .other && LinkEndLabel("answer_lost") == .answerLost)
  for label in ModelLinkCloseCodeLabel.allCases {
    guard let code = UInt16(label.rawValue) else { continue }
    #expect(LinkCloseCode.mayBeSent(code) && ModelLinkCloseCodeLabel(code) == label)
  }
  #expect(ModelLinkCloseCodeLabel(nil) == .noCode && ModelLinkCloseCodeLabel(4000) == .other)
}

/// The settings of the dialer, at their defaults: the fixed values beside them are not settings.
@Test(.timeLimit(.minutes(1))) func theDialersSettingsDefaults() {
  let settings = GatewaySettings()
  #expect(settings.linkRetryInitialSeconds == 1 && GatewaySettings.linkRetryInitialRange == 1...30)
  #expect(settings.linkRetryMaxSeconds == 60 && settings.linkRetryMaxRange == 10...600)
  #expect(settings.linkDownAlertSeconds == 300 && GatewaySettings.linkDownAlertRange == 60...3_600)
  #expect(settings.linkRetryStoppedSeconds == 900 && GatewaySettings.linkRetryStoppedRange == 300...3_600)
  #expect(DialedLinkTimings().answerWait == .seconds(75) && DialedLinkTimings().refusalWait == .seconds(2))
  #expect(LinkDialer.stableAfter == .seconds(60) && LinkDialing.upgradeWait == .seconds(10))
}

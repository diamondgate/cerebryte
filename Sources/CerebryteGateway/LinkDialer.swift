import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSessionServer
import Foundation
import Logging
import NIOCore
import NIOPosix
import Synchronization

/// The gateway's side of its link to the coordinator, the dialer (docs/spec/link.md): it dials, signs in, and carries
/// the gateway's routed sessions over the link, then dials again however the link ends, one link at a time.
///
/// - **One for the gateway.** It holds the gateway's one ``RoutedExchanges``, and is the one observer of its
///   standing, so a gateway makes one, and each link it dials opens on those exchanges.
/// - **One link at a time.** A dial starts only once the link before it has ended, its sessions owed an answer ended
///   with it, its connection has closed, and the wait after it has passed.
/// - **Signing in.** Each dial signs a new `gateway-sign-in` at raw time, under the held roster's version and highest
///   epoch, with the gateway's identity key alone and the longest lifetime, 120 s. A refusal is acted on by its
///   reason: tried again, at once once for `stale_epoch` and `replayed`, then at the normal tier or the slow; parked,
///   for one the gateway's own standing may explain once its roster is read again; or, for one only a change to the
///   gateway or its configuration mends, tried again at the stopped tier, `model_link_sign_in_refused` raised and
///   firing until a sign-in passes, while the gateway goes on serving all else.
/// - **Waiting.** Between dials it waits by ``LinkBackoff``, the normal tier unless something else must change first.
///   The backoff starts again only after a link stayed signed in for 60 s, so two processes signing in as one identity
///   flap slowly.
/// - **Standing.** While the gateway is not serving it closes its link with `1000` and dials none, until it is again.
///   Of two changes of the standing told at once it acts on the later only (``GatewaySessions/observeStanding(_:)``).
/// - **Alerts.** `model_link_down` once each time no link is signed in for `link_down_alert_seconds`;
///   `model_link_protocol_error`, at most once each 10 minutes, for a close for broken framing either way, and when the
///   dialer closes a link for its answers going unwritten three times within `link_down_alert_seconds`.
final class LinkDialer: Sendable {
  /// What a link's end, or a refusal, came to.
  enum Next: Equatable, Sendable {
    /// Dial again after the wait of `tier`.
    case wait(LinkBackoff.Tier)
    /// Dial again at once, once.
    case again
    /// Dial no more until the gateway serves again.
    case park
    /// The gateway stops.
    case shutdown
  }

  /// How long a link must stay signed in for the backoff to start again.
  static let stableAfter: Duration = .seconds(60)
  /// How often `model_link_protocol_error` may be raised for broken framing, and `model_link_sign_in_refused` for a
  /// clock the two sides disagree on.
  static let alertInterval: Duration = .seconds(600)
  /// How many closes for answers gone unwritten within `link_down_alert_seconds` raise `model_link_protocol_error`.
  static let unwrittenClosesAlerted = 3
  /// How often `model_link_dial_failed` is logged for each reason, the rest counted in the next.
  static let dialFailedLogSeconds: Int64 = 60

  private struct State {
    /// The latest standing acted on, and its sequence.
    var standing: (value: GatewayStanding, sequence: UInt64)
    var parked = false
    /// Whether the last refusal was one only a change to the gateway or its configuration mends, and no sign-in has
    /// passed since: `model_link_sign_in_refused` fires.
    var stopped = false
    var link: DialedLinkHandle?
    var signedInAt: Duration?
    /// Whether a link is signed in, and the outage, counted from 1 at the start, that a link lost begins.
    var up = false
    var outage: UInt64 = 1
    var downSince: Duration = .zero
    /// When each alert raised at most once each ``LinkDialer/alertInterval`` was last raised.
    var lastRaised: [AlertLabel: Duration] = [:]
    var unwrittenCloses: [Duration] = []
    var dialFailures = EventWindow(seconds: LinkDialer.dialFailedLogSeconds)
  }

  let exchanges: RoutedExchanges
  private let target: LinkTarget
  private let gateway: Gateway
  private let settings: GatewaySettings
  private let alerts: AlertSink
  private let logger: Logger
  private let timer: LinkTimer
  private let refreshRoster: @Sendable () async -> Void
  private let random: @Sendable () -> Double
  private let timings: DialedLinkTimings
  private let interleaving: DialedLink.Interleaving
  private let group: any EventLoopGroup
  private let state: Mutex<State>
  private let wakes: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)
  private let outages:
    (stream: AsyncStream<(UInt64, Duration)>, continuation: AsyncStream<(UInt64, Duration)>.Continuation)

  /// - Parameters:
  ///   - refreshRoster: reads the directory through the gateway's session with the coordinator.
  ///   - random: a value in 0..<1, for the backoff's jitter.
  init(
    gateway: Gateway, target: LinkTarget, settings: GatewaySettings, alerts: AlertSink, logger: Logger,
    timer: LinkTimer, refreshRoster: @escaping @Sendable () async -> Void,
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
    timings: DialedLinkTimings = DialedLinkTimings(),
    interleaving: DialedLink.Interleaving = DialedLink.Interleaving(),
    group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton
  ) {
    self.gateway = gateway
    self.target = target
    self.settings = settings
    self.alerts = alerts
    self.logger = logger
    self.timer = timer
    self.refreshRoster = refreshRoster
    self.random = random
    self.timings = timings
    self.interleaving = interleaving
    self.group = group
    exchanges = RoutedExchanges(
      sessions: gateway.sessions, settings: settings, metrics: gateway.metrics, timer: timer,
      closeWait: .nanoseconds(timings.closeWait.nanoseconds))
    let judged = gateway.sessions.standingJudged
    state = Mutex(State(standing: (judged.standing, judged.sequence)))
    wakes = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    outages = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    gateway.sessions.observeStanding { [weak self] standing, sequence in
      self?.standingChanged(standing, sequence)
    }
    // A change judged while the observer was set, told to none: the later of it and the one held is acted on.
    let latest = gateway.sessions.standingJudged
    standingChanged(latest.standing, latest.sequence)
  }

  private var metrics: MetricRegistry { gateway.metrics }

  /// Dials until the task is canceled, closing the link held then with `1000`. A dial loop stopped by a refusal
  /// leaves the gateway up: this returns only once the task is canceled.
  func run() async {
    metrics.set(MetricCatalog.modelLinkUp, to: 0)
    metrics.set(MetricCatalog.modelLinkSignInRefusedFiring, to: 0)
    outages.continuation.yield((1, .zero))
    await withDiscardingTaskGroup { group in
      group.addTask { await self.watchOutages() }
      await self.dialLoop()
      if Task.isCancelled { group.cancelAll() }
    }
  }

  // MARK: The standing

  /// A change of the standing, `sequence` its order: one older than the last acted on is dropped. Leaving serving
  /// closes the link held; coming back to it ends a park.
  func standingChanged(_ standing: GatewayStanding, _ sequence: UInt64) {
    let link = state.withLock { state -> DialedLinkHandle?? in
      guard sequence >= state.standing.sequence else { return nil }
      state.standing = (standing, sequence)
      return .some(standing == .serving ? nil : state.link)
    }
    guard let link else { return }
    link?.close(.normal, reason: "not_serving")
    wakes.continuation.yield()
  }

  private var serving: Bool { state.withLock { $0.standing.value == .serving } }

  /// Judges the standing again on a roster read again now: parked when it is not serving, `otherwise` when it is.
  private func judgeStanding(otherwise: Next) async -> Next {
    await refreshRoster()
    gateway.sessions.sweep()
    let judged = gateway.sessions.standingJudged
    standingChanged(judged.standing, judged.sequence)
    return serving ? otherwise : .park
  }

  /// Waits while the gateway is not serving: false once the task is canceled.
  private func waitWhileNotServing(_ wakes: inout AsyncStream<Void>.Iterator) async -> Bool {
    while !serving {
      let standing = state.withLock { state in
        defer { state.parked = true }
        return state.parked ? nil : state.standing.value
      }
      if let standing { logger.notice("model_link_parked", metadata: ["standing": "\(standing.rawValue)"]) }
      guard await wakes.next() != nil else { return false }
    }
    state.withLock { $0.parked = false }
    return !Task.isCancelled
  }

  // MARK: Dialing

  private func dialLoop() async {
    var backoff = LinkBackoff(settings)
    var wakes = wakes.stream.makeAsyncIterator()
    var retriedAtOnce = false
    while await waitWhileNotServing(&wakes) {
      let (next, logged) = await dialOnce(&backoff, retriedAtOnce: retriedAtOnce)
      retriedAtOnce = next == .again
      switch next {
      case .shutdown:
        logged(nil)
        return
      case .again, .park: logged(nil)
      case .wait(let tier):
        let wait = backoff.next(tier, random: random)
        logged(wait)
        do {
          try await timer.sleep(wait)
        } catch {
          return
        }
      }
    }
  }

  /// One dial, and what it came to: what to do next, and its line logged with the wait before the next dial.
  private func dialOnce(
    _ backoff: inout LinkBackoff, retriedAtOnce: Bool
  ) async -> (Next, (Duration?) -> Void) {
    let signIn: (encoded: Data, signed: Logger.Metadata)
    do {
      signIn = try newSignIn()
    } catch {
      return dialFailed(.signingFailed, reason: "signing_failed", next: .wait(.slow))
    }
    let environment = DialedLinkEnvironment(
      signIn: signIn.encoded, exchanges: exchanges, metrics: metrics,
      signedIn: { [weak self] in self?.signedIn(signIn.signed) }, timings: timings,
      interleaving: interleaving)
    switch await LinkDialing.dial(target, environment, group: group) {
    case .unreachable: return dialFailed(.unreachable, reason: "unreachable", next: .wait(.normal))
    case .notUpgraded: return dialFailed(.notUpgraded, reason: "not_upgraded", next: .wait(.slow))
    case .subprotocolMismatch:
      return dialFailed(.subprotocolMismatch, reason: "subprotocol_mismatch", next: .wait(.slow))
    case .linked(let channel, let handle):
      let end = await held(handle, on: channel)
      let upFor = linkEnded(end)
      if let upFor, upFor >= Self.stableAfter { backoff.reset() }
      return await next(after: end, upFor: upFor, retriedAtOnce: retriedAtOnce)
    }
  }

  /// A new sign-in, signed now, and the epoch and roster version it was signed under, as its pass logs them.
  private func newSignIn() throws -> (encoded: Data, signed: Logger.Metadata) {
    let held = gateway.roster.held
    let signer = RosterKeySigner(
      id: gateway.identity.nodeID, key: gateway.identity.signingKey, fleetID: held.head.document.fleetID,
      clock: gateway.clock.clockGuard.rawClock)
    let encoded = try signer.sign(
      .gatewaySignIn, body: GatewaySignIn.Body(service: GatewaySignIn.modelService),
      rosterVersion: held.head.rosterVersion, epoch: held.highestEpochSeen,
      lifetime: GatewaySignIn.maximumLifetime,
      audience: GatewaySignIn.audience
    ).encoded
    return (encoded, ["epoch": "\(held.highestEpochSeen)", "roster_version": "\(held.head.rosterVersion)"])
  }

  /// Holds the link on `channel` until it ends and its connection closes, closing it with `1000` should the task be
  /// canceled first.
  private func held(_ handle: DialedLinkHandle, on channel: any Channel) async -> LinkEnd {
    state.withLock { $0.link = handle }
    // Left serving as the link was dialed: the standing's close found no link to close.
    if !serving { handle.close(.normal, reason: "not_serving") }
    let end = await withTaskCancellationHandler {
      (try? await handle.ended.get()) ?? LinkEnd()
    } onCancel: {
      handle.close(.normal, reason: "shutdown")
    }
    try? await channel.closeFuture.get()
    state.withLock { $0.link = nil }
    return end
  }

  /// The sign-in, signed under `signed`, passed: the link is up, and `model_link_sign_in_refused` firing clears.
  private func signedIn(_ signed: Logger.Metadata) {
    let now = timer.elapsed()
    let (downFor, wasStopped) = state.withLock { state in
      defer { state.stopped = false }
      state.signedInAt = now
      state.up = true
      return (now - state.downSince, state.stopped)
    }
    metrics.set(MetricCatalog.modelLinkUp, to: 1)
    metrics.increment(MetricCatalog.modelLinkDialsTotal, labels: [LabelValue(ModelLinkDialResult.signedIn)])
    var metadata = signed
    metadata["coordinator"] = "\(target.authority)"
    metadata["after_seconds"] = "\(downFor.components.seconds)"
    logger.info("model_link_signed_in", metadata: metadata)
    if wasStopped {
      metrics.set(MetricCatalog.modelLinkSignInRefusedFiring, to: 0)
      logger.info("model_link_sign_in_refused_cleared", metadata: ["coordinator": "\(target.authority)"])
    }
  }

  /// A link ended: how long it was signed in, nil for one never signed in. A link lost begins an outage.
  private func linkEnded(_ end: LinkEnd) -> Duration? {
    let now = timer.elapsed()
    let lost = state.withLock { state -> (UInt64, Duration)? in
      defer { state.signedInAt = nil }
      guard state.up else { return nil }
      state.up = false
      state.outage += 1
      state.downSince = now
      return (state.outage, now - (state.signedInAt ?? now))
    }
    count(end.close)
    guard let (outage, upFor) = lost else { return nil }
    metrics.set(MetricCatalog.modelLinkUp, to: 0)
    outages.continuation.yield((outage, now))
    return upFor
  }

  // MARK: Deciding

  /// What the end of a link signed in for `upFor`, nil for one never signed in, comes to, and its line, to log with
  /// the wait before the next dial; `retriedAtOnce` when the link was dialed at once after the one before it.
  func next(
    after end: LinkEnd, upFor: Duration?, retriedAtOnce: Bool
  ) async -> (Next, (Duration?) -> Void) {
    if let refusal = end.refusal {
      metrics.increment(MetricCatalog.modelLinkDialsTotal, labels: [LabelValue(ModelLinkDialResult.refused)])
      metrics.increment(
        MetricCatalog.modelLinkSignInRefusalsTotal,
        labels: [LabelValue(Reason(token: refusal.reason ?? "other"))])
      let next = await refused(refusal, retriedAtOnce: retriedAtOnce)
      return (next, { self.logRefusal(refusal, next: next, wait: $0) })
    }
    if !end.signedIn, end.close == .dialer(.normal, reason: "sign_in_unanswered") {
      return dialFailed(.unanswered, reason: "sign_in_unanswered", next: .wait(.normal))
    }
    if !end.signedIn {
      metrics.increment(
        MetricCatalog.modelLinkDialsTotal, labels: [LabelValue(ModelLinkDialResult.unanswered)])
    }
    let next = await closed(end.close, signedIn: end.signedIn)
    return (next, { self.logClose(end, upFor: upFor, next: next, wait: $0) })
  }

  /// What a close comes to.
  private func closed(_ close: LinkEnd.Close, signedIn: Bool) async -> Next {
    switch close {
    case .dropped: return .wait(.normal)
    case .dialer(_, let reason):
      switch reason {
      case "shutdown": return .shutdown
      case "not_serving": return .park
      case "answers_unwritten":
        unwrittenClose()
        return .wait(.normal)
      case "protocol_error", "too_large", "text_message":
        protocolError(sentBy: .dialer, reason)
        return .wait(.slow)
      default: return .wait(.normal)
      }
    case .listener(let code, let answered, _):
      // A close with no code, or one no endpoint may send, answered `1002`, is no more than a drop.
      guard let code, answered == code else { return .wait(.normal) }
      if Self.brokenFraming.contains(code) {
        protocolError(sentBy: .listener, "\(code)")
        return .wait(.slow)
      }
      // A permission lost, or a sign-in decided too late.
      if code == LinkCloseCode.refused.rawValue {
        return signedIn ? await judgeStanding(otherwise: .wait(.slow)) : .wait(.slow)
      }
      return .wait(.normal)
    }
  }

  /// What a refused sign-in comes to, by its reason (docs/operations.md, "Gateway log").
  private func refused(_ refusal: SignInRefusal, retriedAtOnce: Bool) async -> Next {
    let reason = refusal.reason ?? "other"
    switch reason {
    case "roster_unavailable", "verification_busy", "roster_stale", "replay_store_unavailable":
      return .wait(.normal)
    case "clock_behind", "clock_unconfirmed", "clock_quarantined": return .wait(.slow)
    case "not_yet_valid", "expired":
      raiseAtMostEvery(.modelLinkSignInRefused, ["status": "\(refusal.status)", "reason": "\(reason)"])
      return .wait(.slow)
    case "stale_epoch":
      await refreshRoster()
      return retriedAtOnce ? .wait(.normal) : .again
    case "replayed": return retriedAtOnce ? .wait(.slow) : .again
    case "unknown_signer", "invalid_signature", "signer_not_active", "signer_expired", "wrong_identity_kind",
      "vault_node_serves", "permission_not_granted", "binding_expired":
      return await judgeStanding(otherwise: .wait(.slow))
    case _ where Self.stopping.contains(reason):
      let firing = state.withLock { state in
        defer { state.stopped = true }
        return state.stopped
      }
      if !firing {
        alerts.raise(.modelLinkSignInRefused, ["status": "\(refusal.status)", "reason": "\(reason)"])
        metrics.set(MetricCatalog.modelLinkSignInRefusedFiring, to: 1)
      }
      return .wait(.stopped)
    default: return .wait(.slow)
    }
  }

  /// The close codes the coordinator closes with for what the gateway sent, or a proxy for what it could not pass on:
  /// a gateway or a proxy to mend, so dialed again at the slow tier.
  static let brokenFraming: Set<UInt16> = [1002, 1003, 1007, 1009]

  /// The refusals only a change to the gateway or its configuration mends: the wrong coordinator, or one that does
  /// not take what this gateway signs. Each is dialed again at the stopped tier, as a refusal injected on the path, or
  /// a coordinator mended meanwhile, is mended without a restart.
  static let stopping: Set<String> = [
    "wrong_fleet", "wrong_audience", "development_signer_not_accepted", "malformed",
    "unsupported_protocol_version",
    "protocol_version_below_floor", "signer_list_mismatch", "unknown_suite", "suite_below_floor",
    "unexpected_object_type", "body_digest_mismatch", "lifetime_too_long", "unsupported_signer_reference",
    "presence_signer_mismatch", "signers_not_authorized", "body_too_large", "malformed_body",
    "duplicate_member_name", "non_ascii_member_name", "non_integer_number", "unknown_field", "invalid_body",
  ]

  // MARK: Alerts

  /// Raises `model_link_protocol_error` for a close for broken framing, `detail` its code or the dialer's reason for
  /// it, at most once each ``alertInterval``.
  private func protocolError(sentBy side: LinkSideLabel, _ detail: String) {
    raiseAtMostEvery(.modelLinkProtocolError, ["sent_by": "\(side.rawValue)", "close": "\(detail)"])
  }

  /// Raises `alert` unless it was raised within ``alertInterval``.
  private func raiseAtMostEvery(_ alert: AlertLabel, _ details: Logger.Metadata) {
    let now = timer.elapsed()
    let due = state.withLock { state in
      guard state.lastRaised[alert].map({ now - $0 >= Self.alertInterval }) ?? true else { return false }
      state.lastRaised[alert] = now
      return true
    }
    if due { alerts.raise(alert, details) }
  }

  /// A close for answers gone unwritten: the third within `link_down_alert_seconds` raises
  /// `model_link_protocol_error`, and the count starts again.
  private func unwrittenClose() {
    let now = timer.elapsed()
    let window = Duration.seconds(settings.linkDownAlertSeconds)
    let due = state.withLock { state in
      state.unwrittenCloses = state.unwrittenCloses.filter { now - $0 < window } + [now]
      guard state.unwrittenCloses.count >= Self.unwrittenClosesAlerted else { return false }
      state.unwrittenCloses = []
      return true
    }
    if due {
      alerts.raise(
        .modelLinkProtocolError,
        ["sent_by": "dialer", "close": "answers_unwritten", "closes": "\(Self.unwrittenClosesAlerted)"])
    }
  }

  /// Raises `model_link_down` once for each outage that lasts `link_down_alert_seconds`.
  private func watchOutages() async {
    let threshold = Duration.seconds(settings.linkDownAlertSeconds)
    for await (outage, since) in outages.stream {
      let wait = since + threshold - timer.elapsed()
      if wait > .zero {
        do {
          try await timer.sleep(wait)
        } catch {
          return
        }
      }
      let down = state.withLock { !$0.up && $0.outage == outage }
      if down { alerts.raise(.modelLinkDown, ["down_seconds": "\(threshold.components.seconds)"]) }
    }
  }

  // MARK: Counting and logging

  /// Counts a close: the code each side sent, the dialer's answer of `1002` to a code no endpoint may send among them.
  private func count(_ close: LinkEnd.Close) {
    func counted(_ code: UInt16?, _ side: LinkSideLabel) {
      metrics.increment(
        MetricCatalog.modelLinkClosesTotal,
        labels: [LabelValue(ModelLinkCloseCodeLabel(code)), LabelValue(side)])
    }
    switch close {
    case .dropped: break
    case .dialer(let code, _): counted(code.rawValue, .dialer)
    case .listener(let code, let answered, _):
      // A close too short to hold a code carried something, unlike one with none.
      if code == nil, answered != nil {
        metrics.increment(
          MetricCatalog.modelLinkClosesTotal,
          labels: [LabelValue(ModelLinkCloseCodeLabel.other), LabelValue(LinkSideLabel.listener)])
      } else {
        counted(code, .listener)
      }
      if let answered, answered != code { counted(answered, .dialer) }
    }
  }

  private func dialFailed(
    _ result: ModelLinkDialResult, reason: String, next: Next
  ) -> (Next, (Duration?) -> Void) {
    metrics.increment(MetricCatalog.modelLinkDialsTotal, labels: [LabelValue(result)])
    return (
      next,
      { wait in
        let now = self.timer.elapsed().components.seconds
        guard let suppressed = self.state.withLock({ $0.dialFailures.admit(reason, at: now) }) else { return }
        var metadata = Self.next(next, wait)
        metadata["reason"] = "\(reason)"
        metadata["coordinator"] = "\(self.target.authority)"
        metadata["suppressed"] = "\(suppressed)"
        self.logger.notice("model_link_dial_failed", metadata: metadata)
      }
    )
  }

  private func logRefusal(_ refusal: SignInRefusal, next: Next, wait: Duration?) {
    var metadata = Self.next(next, wait)
    metadata["status"] = "\(refusal.status)"
    metadata["reason"] = "\(refusal.reason ?? "other")"
    logger.warning("model_link_sign_in_refused", metadata: metadata)
    if next == .wait(.stopped) {
      var stopped = Self.next(next, wait)
      stopped["reason"] = "\(refusal.reason ?? "other")"
      logger.error("model_link_stopped", metadata: stopped)
    }
  }

  private func logClose(_ end: LinkEnd, upFor: Duration?, next: Next, wait: Duration?) {
    var metadata = Self.next(next, wait)
    metadata["sessions_ended"] = "\(end.sessionsEnded)"
    metadata["up_seconds"] = "\(upFor?.components.seconds ?? 0)"
    let code: UInt16?
    switch end.close {
    case .dropped:
      code = nil
      metadata["reason"] = "dropped"
    case .dialer(let sent, let reason):
      code = sent.rawValue
      metadata["sent_by"] = "dialer"
      metadata["code"] = "\(sent.rawValue)"
      metadata["reason"] = "\(reason)"
    case .listener(let received, let answered, let replaced):
      code = received
      metadata["sent_by"] = "listener"
      metadata["code"] = "\(received.map { "\($0)" } ?? (answered == nil ? "none" : "other"))"
      metadata["answered"] = "\(answered.map { "\($0)" } ?? "none")"
      metadata["reason"] = "\(replaced ? "replaced" : "peer_closed")"
    }
    if let code, Self.brokenFraming.contains(code) || code == LinkCloseCode.refused.rawValue {
      logger.warning("model_link_closed", metadata: metadata)
    } else {
      logger.info("model_link_closed", metadata: metadata)
    }
  }

  /// What comes next, as a line logs it.
  private static func next(_ next: Next, _ wait: Duration?) -> Logger.Metadata {
    switch next {
    case .wait(let tier):
      ["next": "retry", "tier": "\(tier.rawValue)", "retry_in_seconds": "\(wait?.components.seconds ?? 0)"]
    case .again: ["next": "retry", "retry_in_seconds": "0"]
    case .park: ["next": "park"]
    case .shutdown: ["next": "shutdown"]
    }
  }
}

extension ModelLinkCloseCodeLabel {
  /// The label of close code `code`, `none` for a close that carried none, `other` for one not listed.
  init(_ code: UInt16?) {
    guard let code else {
      self = .noCode
      return
    }
    self = ModelLinkCloseCodeLabel(rawValue: "\(code)") ?? .other
  }
}

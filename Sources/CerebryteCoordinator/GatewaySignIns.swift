import CerebryteCore
import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSessionServer
import CerebryteStorage
import Foundation
import Logging
import Synchronization

/// The coordinator's checks of the sign-in a gateway opens its link with (docs/spec/link.md, "The sign-in"), in this
/// order, each refusal ending them:
///
/// 1. the coordinator's clock takes new work: while it refuses, so is the sign-in, for the clock's reason
///    (`clock_behind`, `clock_unconfirmed` or `clock_quarantined`), as the API refuses a request;
/// 2. a roster is held (`roster_unavailable`);
/// 3. one of the verifications of signatures nothing has authenticated is free (`verification_busy`), and is held for
///    the checks that follow;
/// 4. every check of the sign-in against the roster held, in the spec's order
///    (``GatewaySignInVerifier/check(_:current:highestEpochSeen:)``);
/// 5. it is recorded against replay in the coordinator's own store, which survives a restart, so a captured sign-in
///    is never taken twice (``GatewaySignInVerifier/commit(_:)``).
///
/// A sign-in that passes holds its link for its gateway, in place of the one held before (``GatewayLinks``), once it
/// is checked again against a roster adopted meanwhile; one with a new identity key first ends its gateway's routed
/// sessions to the old one. A refused one is answered with its Problem, and the link is then closed with `1008`.
/// Each is counted in `gateway_link_sign_ins_total`, each refusal in `gateway_link_sign_in_refusals_total` by its
/// reason too; a link held is logged as `gateway_link_signed_in`, and a refusal as `gateway_link_sign_in_refused` at
/// most once a minute for each reason, since anyone can send one.
final class GatewaySignIns: Sendable {
  /// Seconds between two `gateway_link_sign_in_refused` lines of one reason; the refusals between are counted.
  static let logWindowSeconds: Int64 = 60

  private let links: GatewayLinks
  private let clockGuard: ClockGuard
  private let roster: @Sendable () -> RosterHolder.Trust?
  private let verifier: GatewaySignInVerifier
  private let verifications: VerificationSlots?
  private let metrics: MetricRegistry
  private let logger: Logger
  private let endRouted: @Sendable (_ gateway: String, _ reason: SessionCloseReason) -> Void
  private let lines = Mutex(EventWindow(seconds: GatewaySignIns.logWindowSeconds))

  /// - Parameters:
  ///   - roster: the roster held now.
  ///   - replayStore: the coordinator's own, which survives a restart.
  ///   - verifications: the cap on checks of unauthenticated signatures the coordinator's other checks share; nil
  ///     when nothing caps them.
  ///   - endRouted: ends a gateway's routed sessions, for a reason.
  init(
    links: GatewayLinks, clockGuard: ClockGuard, roster: @escaping @Sendable () -> RosterHolder.Trust?,
    replayStore: any ReplayStore, verifications: VerificationSlots?, metrics: MetricRegistry, logger: Logger,
    endRouted: @escaping @Sendable (_ gateway: String, _ reason: SessionCloseReason) -> Void
  ) {
    self.links = links
    self.clockGuard = clockGuard
    self.roster = roster
    verifier = GatewaySignInVerifier(clock: clockGuard.clock, replayStore: replayStore)
    self.verifications = verifications
    self.metrics = metrics
    self.logger = logger
    self.endRouted = endRouted
  }

  /// Checks `object`, the first message of `link`, and holds the link when it passes.
  func signIn(_ object: Data, on link: LinkHandle) -> LinkSignInDecision {
    if let reason = clockGuard.status.state.refusalReason { return refused(.clockRefused(reason: reason)) }
    guard let trust = roster() else { return refused(.queue(.rosterUnavailable)) }
    let verifier = verifier
    let check = { () throws(GatewaySignInRejection) -> VerifiedGatewaySignIn in
      try verifier.commit(
        verifier.check(object, current: trust.roster, highestEpochSeen: trust.highestEpochSeen))
    }
    let verified: VerifiedGatewaySignIn?
    do throws(GatewaySignInRejection) {
      if let verifications {
        verified = try verifications.run(nil, check)
      } else {
        verified = try check()
      }
    } catch {
      return refused(.gatewaySignIn(error))
    }
    guard let verified else { return refused(.queue(.verificationBusy)) }
    // The verifier found the signer in this roster, so its entry is there.
    guard let identity = trust.roster.document.identities.first(where: { $0.id == verified.signer }) else {
      return refused(.gatewaySignIn(.object(.unknownSigner)))
    }
    let servesUntil: Int64?
    let replaced: Bool
    switch links.hold(
      link, under: verified, checked: trust.roster, identityKey: identity.identityKey, ending: endRouted)
    {
    // A link that closed while its sign-in was checked holds nothing, so its sign-in is neither accepted nor refused.
    case .closed: return .abandoned
    case .refused(let rejection): return refused(.gatewaySignIn(rejection))
    case .held(let until, let replacing): (servesUntil, replaced) = (until, replacing)
    }
    count(.accepted)
    let now = wholeSeconds(clockGuard.clock.now())
    logger.info(
      "gateway_link_signed_in",
      metadata: [
        "node_id": "\(verified.signer)", "serves_until": "\(servesUntil.map { "\($0)" } ?? "none")",
        "replaced": "\(replaced)", "development": "\(verified.acceptedUnderDevelopmentKey)",
      ])
    return .held(signer: verified.signer, lapsesIn: servesUntil.map { $0 + 1 - now })
  }

  /// The refusal of a sign-in for `problem`: its status and its Problem, as the API would answer it.
  private func refused(_ problem: APIProblem) -> LinkSignInDecision {
    count(.refused)
    metrics.increment(
      MetricCatalog.gatewayLinkSignInRefusalsTotal, labels: [LabelValue(Reason(token: problem.reason))])
    let now = clockGuard.elapsed.components.seconds
    if let suppressed = lines.withLock({ $0.admit(problem.reason, at: now) }) {
      logger.notice(
        "gateway_link_sign_in_refused",
        metadata: ["reason": "\(problem.reason)", "suppressed": "\(suppressed)"])
    }
    let answer = SessionDispatcher.problem(problem)
    return .refused(LinkReply(status: UInt16(answer.status), body: answer.body))
  }

  private func count(_ result: HandlingResult) {
    metrics.increment(MetricCatalog.gatewayLinkSignInsTotal, labels: [LabelValue(result)])
  }
}

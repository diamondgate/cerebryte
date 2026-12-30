import CerebryteMetrics
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteSessionServer
import Logging
import Synchronization

/// The gateway links the coordinator holds: one for each gateway, under the sign-in that opened it
/// (docs/spec/link.md, "Limits").
///
/// - A sign-in that passes later replaces the link held for its gateway, however the two were issued: the old link is
///   closed with `1000`, and its exchanges in flight come to nothing, so their initiators are answered
///   `responder_unavailable`. The gateway's routed sessions survive it, as they survive a link that drops.
/// - Each link held is checked again against every roster the coordinator adopts, on each sweep, and once its signer's
///   last second of serving has passed (``recheck(ending:)``). A gateway that may no longer serve has its routed
///   sessions ended and its link closed with `1008`, as does one the roster gives a new identity key, since the link
///   was signed in with the old one.
/// - Each end of a routed session the session table makes is told to its gateway's link held then, as an `ended`.
final class GatewayLinks: Sendable {
  private struct Held {
    let link: LinkHandle
    var signIn: VerifiedGatewaySignIn
    /// The identity key the sign-in was checked under.
    let identityKey: RosterPublicKey
  }

  private let held = Mutex<[String: Held]>([:])
  private let clock: any VerifyingClock
  private let roster: @Sendable () -> RosterHolder.Trust?
  private let metrics: MetricRegistry
  private let logger: Logger

  /// - Parameters:
  ///   - clock: the coordinator's guarded clock, which links are checked again at.
  ///   - roster: the roster held now.
  init(
    clock: any VerifyingClock, roster: @escaping @Sendable () -> RosterHolder.Trust?, metrics: MetricRegistry,
    logger: Logger
  ) {
    self.clock = clock
    self.roster = roster
    self.metrics = metrics
    self.logger = logger
  }

  /// The link held for `gateway`, if any.
  func link(for gateway: String) -> LinkHandle? { held.withLock { $0[gateway]?.link } }

  /// Holds `link` for the signer of `signIn`, checked under `identityKey`, replacing the link held for it, which is
  /// closed. Answers whether it replaced one; nil, holding nothing, when `link` has begun to close.
  func hold(_ link: LinkHandle, under signIn: VerifiedGatewaySignIn, identityKey: RosterPublicKey) -> Bool? {
    let replaced = held.withLock { held -> LinkHandle?? in
      // Checked under the lock its close takes to let it go, so a link closed meanwhile is never held.
      guard !link.isClosed else { return .none }
      let replaced = held[signIn.signer]?.link
      held[signIn.signer] = Held(link: link, signIn: signIn, identityKey: identityKey)
      metrics.set(MetricCatalog.gatewayLinks, to: Double(held.count))
      return .some(replaced)
    }
    guard let replaced else { return nil }
    replaced?.close(.normal, reason: "replaced")
    return replaced != nil
  }

  /// Lets `link` go, as it closes, when it is the one held for its gateway.
  func release(_ link: LinkHandle) {
    held.withLock { held in
      guard let gateway = held.first(where: { $0.value.link === link })?.key else { return }
      held[gateway] = nil
      metrics.set(MetricCatalog.gatewayLinks, to: Double(held.count))
    }
  }

  /// Tells each gateway, on the link held for it, of the routed sessions of `ends` that were forwarded to it and end
  /// with a reason the link names.
  func tell(_ ends: [RoutedEnd]) {
    for end in ends {
      guard let reason = end.reason, let requestID = end.requestID, let link = link(for: end.responder) else {
        continue
      }
      link.sendEnded(requestID: requestID, sessionID: end.sessionID, reason: reason)
    }
  }

  /// Checks every link held against the roster held now, at the coordinator's clock: its signer is checked as a
  /// sign-in's is (``GatewaySignInVerifier/recheck(_:against:at:)``), and its identity key must be the one it signed in
  /// with. A link that passes may serve until the second the roster now gives, and is checked again once that has
  /// passed. For one that fails, `ending` is given its gateway and why its routed sessions end, while its link is still
  /// held, so each `ended` goes out on it; then the link is closed with `1008`.
  func recheck(ending: (_ gateway: String, _ reason: SessionCloseReason) -> Void) {
    guard let trust = roster() else { return }
    let now = wholeSeconds(clock.now())
    for (gateway, link) in held.withLock({ $0.map { ($0.key, $0.value) } }) {
      let lost: (reason: String, sessions: SessionCloseReason)
      do {
        let kept = try GatewaySignInVerifier.recheck(link.signIn, against: trust.roster, at: now)
        let key = trust.roster.document.identities.first { $0.id == gateway }?.identityKey
        guard key != link.identityKey else {
          held.withLock { held in
            if held[gateway]?.link === link.link { held[gateway]?.signIn = kept }
          }
          link.link.serve(lapsingIn: kept.servesUntil.map { $0 + 1 - now })
          continue
        }
        lost = ("identity_key_changed", .rosterEntryChanged)
      } catch {
        lost = (error.reason, .responderNotServing)
      }
      ending(gateway, lost.sessions)
      held.withLock { held in
        guard held[gateway]?.link === link.link else { return }
        held[gateway] = nil
        metrics.set(MetricCatalog.gatewayLinks, to: Double(held.count))
      }
      link.link.close(.refused, reason: lost.reason)
    }
  }
}

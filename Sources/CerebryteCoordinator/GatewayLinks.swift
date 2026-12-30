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
///   `responder_unavailable`. The gateway's routed sessions survive it, as they survive a link that drops, unless it
///   signed in with a new identity key: its sessions to the old one are then over.
/// - A link is held under the roster adopted last: one adopted while its sign-in was checked is checked again, as a
///   held link is, as the link is held.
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

  private struct State {
    var links: [String: Held] = [:]
    /// The identity key each gateway last signed in with, kept once its link is let go, as its routed sessions are,
    /// until a roster no longer lets it serve.
    var keys: [String: RosterPublicKey] = [:]
  }

  /// What holding a link whose sign-in passed came to.
  enum Holding: Equatable {
    /// The link had begun to close, so nothing is held.
    case closed
    /// A roster adopted since the sign-in was checked no longer lets its signer serve, or gave it a new identity key.
    case refused(GatewaySignInRejection)
    /// Held, its signer serving until that second, nil for no limit; `replaced` when it replaced a link held.
    case held(servesUntil: Int64?, replaced: Bool)
  }

  private let held = Mutex(State())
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
  func link(for gateway: String) -> LinkHandle? { held.withLock { $0.links[gateway]?.link } }

  /// Holds `link` for the signer of `signIn`, checked under `checked` with `identityKey`, replacing the link held for
  /// it, which is closed. A signer that signed in before with another identity key first has `ending` given it and
  /// ``SessionCloseReason/rosterEntryChanged``, so its routed sessions to the old key end before the new link carries
  /// any.
  func hold(
    _ link: LinkHandle, under signIn: VerifiedGatewaySignIn, checked: VerifiedRoster,
    identityKey: RosterPublicKey,
    ending: (_ gateway: String, _ reason: SessionCloseReason) -> Void
  ) -> Holding {
    let signer = signIn.signer
    if held.withLock({ $0.keys[signer].map { $0 != identityKey } ?? false }) {
      ending(signer, .rosterEntryChanged)
    }
    let (holding, replaced) = held.withLock { state -> (Holding, LinkHandle?) in
      // Checked under the lock its close takes to let it go, so a link closed meanwhile is never held.
      guard !link.isClosed else { return (.closed, nil) }
      var signIn = signIn
      // A roster adopted after this read is checked against every link held then, this one included; one adopted
      // since the sign-in's check, and before this read, is checked against here.
      if let trust = roster(), trust.roster.contentHash != checked.contentHash {
        let now = wholeSeconds(clock.now())
        do throws(GatewaySignInRejection) {
          signIn = try GatewaySignInVerifier.recheck(signIn, against: trust.roster, at: now)
        } catch {
          return (.refused(error), nil)
        }
        // Its signature was made with the key the roster no longer gives it.
        let key = trust.roster.document.identities.first { $0.id == signer }?.identityKey
        guard key == identityKey else { return (.refused(.object(.invalidSignature)), nil) }
      }
      let replaced = state.links[signer]?.link
      state.links[signer] = Held(link: link, signIn: signIn, identityKey: identityKey)
      state.keys[signer] = identityKey
      metrics.set(MetricCatalog.gatewayLinks, to: Double(state.links.count))
      return (.held(servesUntil: signIn.servesUntil, replaced: replaced != nil), replaced)
    }
    replaced?.close(.normal, reason: "replaced")
    return holding
  }

  /// Lets `link` go, as it closes, when it is the one held for its gateway.
  func release(_ link: LinkHandle) {
    held.withLock { state in
      guard let gateway = state.links.first(where: { $0.value.link === link })?.key else { return }
      state.links[gateway] = nil
      metrics.set(MetricCatalog.gatewayLinks, to: Double(state.links.count))
    }
  }

  /// Whether `roster` lists `gateway` as a node holding `node.model.serve` at `now`.
  private static func mayServe(_ gateway: String, in roster: VerifiedRoster, at now: Int64) -> Bool {
    guard roster.document.identities.contains(where: { $0.id == gateway && $0.kind == .node }) else {
      return false
    }
    let evaluator = GrantEvaluator(roster: roster)
    return evaluator.holds(.nodeModelServe, by: gateway, evidence: .none, at: now) == .allowed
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
  /// held, so each `ended` goes out on it; then the link is closed with `1008`. The identity key of a gateway the
  /// roster no longer lets serve is forgotten.
  func recheck(ending: (_ gateway: String, _ reason: SessionCloseReason) -> Void) {
    guard let trust = roster() else { return }
    let now = wholeSeconds(clock.now())
    held.withLock { state in
      state.keys = state.keys.filter { gateway, _ in Self.mayServe(gateway, in: trust.roster, at: now) }
    }
    for (gateway, link) in held.withLock({ $0.links.map { ($0.key, $0.value) } }) {
      let lost: (reason: String, sessions: SessionCloseReason)
      do {
        let kept = try GatewaySignInVerifier.recheck(link.signIn, against: trust.roster, at: now)
        let key = trust.roster.document.identities.first { $0.id == gateway }?.identityKey
        guard key != link.identityKey else {
          held.withLock { state in
            if state.links[gateway]?.link === link.link { state.links[gateway]?.signIn = kept }
          }
          link.link.serve(lapsingIn: kept.servesUntil.map { $0 + 1 - now })
          continue
        }
        lost = ("identity_key_changed", .rosterEntryChanged)
      } catch {
        lost = (error.reason, .responderNotServing)
      }
      ending(gateway, lost.sessions)
      held.withLock { state in
        guard state.links[gateway]?.link === link.link else { return }
        state.links[gateway] = nil
        metrics.set(MetricCatalog.gatewayLinks, to: Double(state.links.count))
      }
      link.link.close(.refused, reason: lost.reason)
    }
  }
}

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
///   closed with `1000`, and its exchanges in flight are abandoned: a hello's initiator is answered
///   `responder_unavailable`, and a session with a frame in flight ends (docs/spec/link.md, "Link drops"). The
///   gateway's other routed sessions survive it, as they survive a link that drops; the session table ends those whose
///   gateway's roster entry changes, a new identity key included, link or none.
/// - A link is held under the roster adopted last: one adopted while its sign-in was checked is checked against as
///   the link is held.
/// - Each link held is checked again against every roster the coordinator adopts, on each sweep, and once its signer's
///   last second of serving has passed (``recheck(ending:)``). A gateway that may no longer serve has its routed
///   sessions ended and its link closed with `1008`, as does one the roster gives a new identity key, since the link
///   was signed in with the old one: then only its sessions opened under its old roster entry end, and none opened
///   over a link signed in with the new key.
/// - Each end of a routed session the session table makes is told to its gateway's link held then, as an `ended`.
final class GatewayLinks: Sendable {
  private struct Held {
    let link: LinkHandle
    var signIn: VerifiedGatewaySignIn
    /// The identity key the sign-in was checked under.
    let identityKey: RosterPublicKey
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

  /// The link to forward `gateway`'s routed hellos and frames on: the one held for it, unless the roster held now
  /// gives it another identity key than the one its sign-in was checked under, which its next check closes.
  func forwarding(to gateway: String) -> LinkHandle? {
    let key = roster()?.roster.document.identities.first { $0.id == gateway }?.identityKey
    return held.withLock { held in
      guard let entry = held[gateway], let key, entry.identityKey == key else { return nil }
      return entry.link
    }
  }

  /// Holds `link` for the signer of `signIn`, checked under `checked` with `identityKey`, replacing the link held for
  /// it, which is closed.
  func hold(
    _ link: LinkHandle, under signIn: VerifiedGatewaySignIn, checked: VerifiedRoster,
    identityKey: RosterPublicKey
  ) -> Holding {
    let signer = signIn.signer
    let (holding, replaced) = held.withLock { held -> (Holding, LinkHandle?) in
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
      // Taken under the lock its close takes to let it go, so a link closed meanwhile is never held, and one held is
      // no longer closed for its sign-in's deadline.
      guard link.takeHold() else { return (.closed, nil) }
      let replaced = held[signer]?.link
      held[signer] = Held(link: link, signIn: signIn, identityKey: identityKey)
      metrics.set(MetricCatalog.gatewayLinks, to: Double(held.count))
      return (.held(servesUntil: signIn.servesUntil, replaced: replaced != nil), replaced)
    }
    replaced?.close(.normal, reason: "replaced", wireText: "replaced")
    return holding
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
  /// passed, unless the roster was replaced while it was checked: the check against the newer one, which follows its
  /// adoption, sets that. For one that fails, `ending` is given its gateway, to end those of its routed sessions that
  /// must end, while its link is still held, so each `ended` goes out on it; then the link is closed with `1008`.
  func recheck(ending: (_ gateway: String) -> Void) {
    let (trust, links) = held.withLock { held in (roster(), held.map { ($0.key, $0.value) }) }
    guard let trust else { return }
    let now = wholeSeconds(clock.now())
    for (gateway, link) in links {
      let lost: String
      do {
        let kept = try GatewaySignInVerifier.recheck(link.signIn, against: trust.roster, at: now)
        let key = trust.roster.document.identities.first { $0.id == gateway }?.identityKey
        guard key != link.identityKey else {
          held.withLock { held in
            // Under the lock, so a check against an older roster never sets the lapse a newer one gave.
            guard held[gateway]?.link === link.link, roster()?.roster.contentHash == trust.roster.contentHash
            else { return }
            held[gateway]?.signIn = kept
            link.link.serve(lapsingIn: kept.servesUntil.map { $0 + 1 - now })
          }
          continue
        }
        lost = "identity_key_changed"
      } catch {
        lost = error.reason
      }
      ending(gateway)
      held.withLock { held in
        guard held[gateway]?.link === link.link else { return }
        held[gateway] = nil
        metrics.set(MetricCatalog.gatewayLinks, to: Double(held.count))
      }
      link.link.close(.refused, reason: lost)
    }
  }
}

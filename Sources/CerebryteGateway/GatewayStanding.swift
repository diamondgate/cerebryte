import CerebryteProtocol
import Foundation

/// Whether a roster lets the gateway answer sessions as its node id with its key at a time (docs/spec/gateway.md, "The
/// gateway node"): only an active node listed with that key that holds `node.model.serve` and neither `node.route` nor
/// `node.jobs.run`, under an id other than `coordinator`. Enrollment refuses to pin an identity that is not serving, a start refuses to run as
/// one, and a running gateway checks again with every roster it adopts and every sweep, answering no session while it
/// is not. The raw value is the log token.
public enum GatewayStanding: String, Sendable, CaseIterable {
  case serving
  /// The id is `coordinator`, so a hello to it would name the coordinator's own audience, and none can reach it.
  case reservedID = "reserved_id"
  /// The roster does not list the id.
  case notInRoster = "not_in_roster"
  /// The roster lists the id suspended, revoked or past its expiry.
  case notActive = "not_active"
  /// The roster lists the id with another key: the identity's key was rotated, and the gateway's is not it.
  case keyRotated = "key_rotated"
  /// No live binding gives the id `node.model.serve`.
  case modelServeNotHeld = "node_model_serve_not_held"
  /// The id may route as the coordinator: a gateway never is the coordinator.
  case routeHeld = "node_route_held"
  /// The id may claim and run jobs: a gateway never is a worker.
  case jobsRunHeld = "node_jobs_run_held"

  /// The id the coordinator answers its own sessions under, which no gateway may take.
  public static let coordinatorID = "coordinator"

  /// `id`'s standing, signing with the raw public key `key`, under `roster` at the time `clock` reads, by its live
  /// bindings, whatever their scope. A verifying clock, so a raw reading cannot be judged by.
  public init(of id: String, key: Data, in roster: VerifiedRoster, on clock: any VerifyingClock) {
    let now = wholeSeconds(clock.now())
    guard id != Self.coordinatorID else {
      self = .reservedID
      return
    }
    let grants = GrantEvaluator(roster: roster)
    func holds(_ permission: Permission) -> AuthorizationDecision {
      grants.holds(permission, by: id, evidence: .none, at: now)
    }
    let serve = holds(.nodeModelServe)
    switch serve {
    case .denied(.unknownSubject):
      self = .notInRoster
    case .denied(.subjectNotActive):
      self = .notActive
    case _ where roster.entry(for: .rosterKey(id))?.identityKey?.rawRepresentation != key:
      self = .keyRotated
    case .denied:
      self = .modelServeNotHeld
    case .allowed:
      if holds(.nodeRoute) == .allowed {
        self = .routeHeld
      } else if holds(.nodeJobsRun) == .allowed {
        self = .jobsRunHeld
      } else {
        self = .serving
      }
    }
  }
}

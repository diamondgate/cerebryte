import CerebryteDeviceEnrollment
import Foundation

/// How the client reaches the coordinator's signed directory: the one read outside a session, since the client needs a
/// current roster before it can check a session's handshake. Nothing it carries is trusted: the client verifies every
/// roster and checkpoint itself.
public protocol DirectoryCarrier: Sendable {
  /// Sends a signed `directory-request` once, and answers the directory's rosters or the coordinator's refusal.
  /// Throws when no answer the API defines came back. Never retries.
  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters>
}

/// What the coordinator answered: what was asked for, or a refusal with its stable reason.
public enum CarrierAnswer<Value: Sendable>: Sendable {
  case answer(Value)
  case refused(CoordinatorProblem)
}

extension CarrierAnswer: Equatable where Value: Equatable {}

/// Why the client could not reach the coordinator, or would not trust what it reached. ``reason`` is a stable string
/// suitable as a log field or metric label.
public enum ClientError: Error, Equatable, Sendable {
  /// No checkpoint for the roster held is within the bound, even after asking the directory for a newer one.
  case rosterStale
  /// The coordinator refused.
  case refused(CoordinatorProblem)
  /// No answer the API defines came back.
  case unreachable
  /// The client's own database could not be read or written.
  case storeUnavailable
  /// A request could not be signed.
  case signingFailed

  public var reason: String {
    switch self {
    case .rosterStale: "roster_stale"
    case .refused(let problem): problem.reason
    case .unreachable: "coordinator_unreachable"
    case .storeUnavailable: "store_unavailable"
    case .signingFailed: "signing_failed"
    }
  }
}

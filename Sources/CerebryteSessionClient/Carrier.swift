import CerebryteDeviceEnrollment
import CerebryteSession
import Foundation

/// How the client reaches the coordinator's signed directory: the one read outside a session, since the client needs a
/// current roster before it can check a session's handshake. Nothing it carries is trusted: the client verifies every
/// roster and checkpoint itself.
public protocol DirectoryCarrier: Sendable {
  /// Sends a signed `directory-request` once, and answers the directory's rosters or the coordinator's refusal.
  /// Throws when no answer the API defines came back. Never retries.
  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters>
}

/// How the client reaches the coordinator's session operations: the responder hint, the handshake and each frame
/// (docs/spec/session.md). Like the directory, nothing it carries is trusted: the client checks the hint against its own
/// roster and the handshake under it, and every frame opens only under the session's keys. Each call is sent once;
/// one that throws had no answer the API defines. A failure before the connection was made is `RequestNotSent`, or
/// has it under it: nothing of the call left, so the client reports `coordinator_unreachable`. Any other failure
/// leaves it unknown whether the call arrived.
public protocol SessionCarrier: DirectoryCarrier {
  /// The responder the coordinator says answers sessions: a hint the client checks against its own roster.
  func responder() async throws -> CarrierAnswer<ResponderHint>
  /// Sends a signed `session-hello`, and answers the responder's signed `session-accept`, exact bytes.
  func open(_ hello: Data) async throws -> CarrierAnswer<Data>
  /// Sends one frame, and answers the responder's frame, or nil when it answers none: a `finish` or a `close`.
  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?>
}

/// Who answers sessions, as the coordinator says: its roster id.
public struct ResponderHint: Equatable, Sendable {
  public let id: String

  public init(id: String) { self.id = id }
}

/// What the coordinator answered: what was asked for, or a refusal with its stable reason.
public enum CarrierAnswer<Value: Sendable>: Sendable {
  case answer(Value)
  case refused(CoordinatorProblem)
}

extension CarrierAnswer: Equatable where Value: Equatable {}

/// Why the client could not reach the coordinator, or would not trust what it reached. ``reason`` is a stable string
/// suitable as a log field or metric label.
public indirect enum ClientFailure: Error, Equatable, Sendable {
  /// No checkpoint for the roster held is within the bound, even after asking the directory for a newer one.
  case rosterStale
  /// The responder the coordinator names is not an active node holding `node.route` in the client's roster, even
  /// after asking the directory for a newer one. No hello was sent to it.
  case responderNotRouting(String)
  /// The responder the caller named is not an active node holding the serving permission of the service it chose in
  /// the client's roster, even after asking the directory for a newer one. No hello was sent to it.
  case responderNotServing(String)
  /// The handshake was refused here: the accept failed a check (docs/spec/session.md, "The accept").
  case handshake(SessionRejection)
  /// A request could not be sealed in a frame, or a frame was refused and no new session could carry it.
  case frame(SessionFrameError)
  /// The client has closed: it sends nothing more.
  case closed
  /// The coordinator refused.
  case refused(CoordinatorProblem)
  /// No answer the API defines came back. When this follows a request frame that may have left, the failure is
  /// ``outcomeUnknown(_:)``; a frame the carrier never connected to send is this, and may be sent in a new session.
  case unreachable
  /// A request frame left the client and no authenticated response came back, for the failure wrapped: the request
  /// may or may not have been carried out. Nothing the client was told outside the session can settle which, since a
  /// relay can forge it.
  case outcomeUnknown(ClientFailure)
  /// The client's own database could not be read or written.
  case storeUnavailable
  /// A request could not be signed.
  case signingFailed

  public var reason: String {
    switch self {
    case .rosterStale: "client_roster_stale"
    case .responderNotRouting: "responder_not_routing"
    case .responderNotServing: "responder_not_serving"
    case .handshake(let rejection): rejection.reason
    case .frame(.rejected(let rejection)): rejection.rawValue
    case .frame(.ended(let end)): end.rawValue
    case .frame(.outOfTurn): "out_of_turn"
    case .frame(.messageTooLarge): "message_too_large"
    case .frame(.invalidMessage): "invalid_message"
    case .closed: "client_closed"
    case .refused(let problem): problem.reason
    case .unreachable: "coordinator_unreachable"
    case .outcomeUnknown: "outcome_unknown"
    case .storeUnavailable: "store_unavailable"
    case .signingFailed: "signing_failed"
    }
  }
}

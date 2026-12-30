/// The peer a request comes from, for reads, which are not signed individually. Package-internal: only the
/// session layer, inside this package, may say who is asking.
package enum RequestPrincipal {
  /// The roster id of the peer an encrypted session authenticated, set by ``SessionDispatcher`` for the length
  /// of one request inside a session. Nothing sets it for a request outside one, so a read there answers 401
  /// `session_required`: it fails closed.
  @TaskLocal package static var current: String?

  /// ``current`` when the frame carrying the request opened no later than ``JobObjects/heartbeatFreshness`` after its
  /// session's previous frame, by the coordinator's monotonic clock, in a session the direct listener took; nil
  /// otherwise, and always in a relayed one (``SessionExchange/livenessEvidence``). Set by ``SessionDispatcher`` with
  /// ``current``, it is evidence that the peer was alive that recently, and no authority: only a heartbeat's refusal
  /// for its time reads it (docs/spec/session.md, "Liveness").
  @TaskLocal package static var recentFrame: String?

  static func required() throws(APIProblem) -> String {
    guard let current else { throw .sessionRequired }
    return current
  }
}

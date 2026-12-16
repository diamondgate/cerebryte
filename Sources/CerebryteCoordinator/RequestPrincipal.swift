/// The peer a request comes from, for reads, which are not signed individually. Package-internal: only the
/// session layer, inside this package, may say who is asking.
package enum RequestPrincipal {
  /// The roster id of the peer an encrypted session authenticated, set by the session layer for the length
  /// of one request. No session layer exists yet, so nothing sets it on the listener and reads answer 401
  /// `session_required`: they fail closed.
  @TaskLocal package static var current: String?

  static func required() throws(APIProblem) -> String {
    guard let current else { throw .sessionRequired }
    return current
  }
}

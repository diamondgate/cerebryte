/// The listener a request arrived on: the coordinator's own, or a relay's. Only the coordinator knows it, from where it
/// took the request, never from anything the request or its client says. Never sent or signed (docs/spec/session.md,
/// "Origin").
package enum RequestOrigin: Sendable {
  /// The coordinator's own listener, or a caller in its own process.
  case direct
  /// A relay, which carries what it was given and is trusted with nothing.
  case relay

  /// The origin of the request outside a session being answered, set by the ingress that took it: the direct
  /// listener's middleware (``DirectListenerMiddleware``), or a carrier in the coordinator's own process. Inside a
  /// session it is the session's origin, set by ``SessionDispatcher``. Unset anywhere nothing set it.
  @TaskLocal package static var current: RequestOrigin?

  /// ``current``, or ``relay`` where nothing set it: a request whose ingress said nothing is answered only as a relay's
  /// would be, so an ingress that forgets to set its origin fails closed.
  package static var effective: RequestOrigin { current ?? .relay }
}

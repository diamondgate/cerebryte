import Foundation
import OpenAPIRuntime

/// A carrier's failure before the request left the client: the connection was never made, so nothing of the request
/// was sent and a new session may carry it again. Any other failure stays unknown, since bytes may have left.
package struct RequestNotSent: Error, Equatable, Sendable {
  package init() {}

  /// Reads a transport's failure: not sent only when `error` is a `URLError` of a code that is certain to mean
  /// no connection was made. Each is documented by Apple under
  /// https://developer.apple.com/documentation/foundation/urlerror/code:
  /// - `cannotConnectToHost`: "An attempt to connect to a host failed", the host being down or not accepting
  ///   connections on the port (a refused connection). The connect, not an exchange, is what failed.
  /// - `cannotFindHost`: "The host name for a URL could not be resolved". No address, so no connection.
  /// - `dnsLookupFailed`: "The host address could not be found via DNS lookup" (Apple says it is no longer used,
  ///   and `cannotFindHost` is given instead). No address, so no connection.
  ///
  /// Not mapped, because each can follow bytes that left, or Apple does not say it cannot: `timedOut` (a connect and
  /// a response timeout are the same code), `networkConnectionLost`, `notConnectedToInternet`, a canceled request, the
  /// secure connection codes and every code about a response.
  package init?(_ error: any Error) {
    guard let code = (error as? URLError)?.code else { return nil }
    switch code {
    case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed: self.init()
    default: return nil
    }
  }

  /// Whether `error`, or the transport failure under the generated client's wrapper, is ``RequestNotSent``.
  package static func caused(_ error: any Error) -> Bool {
    if error is RequestNotSent { return true }
    if let wrapped = error as? ClientError { return caused(wrapped.underlyingError) }
    return false
  }
}

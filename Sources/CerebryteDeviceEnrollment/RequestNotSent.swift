/// A carrier's failure before the request left the client: the connection was never made.
package struct RequestNotSent: Error, Equatable, Sendable {
  package init() {}
}

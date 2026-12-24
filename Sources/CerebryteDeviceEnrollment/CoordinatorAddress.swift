import CerebryteCore
import Foundation

/// Where a client or worker reaches the coordinator: plain HTTP to an IP address literal, on this host or beyond
/// it. Every request is a signed object or travels in an encrypted session, so the address carries no authority
/// and needs no transport security; a name is not taken, since what it resolves to is not the client's to vouch
/// for.
public struct CoordinatorAddress: Equatable, Sendable {
  /// The coordinator's own default address.
  public static let standard = "http://127.0.0.1:23732"

  public let url: URL
  /// Whether the address is a loopback address of this host, for the tools that reach only a coordinator on it.
  public let isLoopback: Bool

  public init(_ string: String) throws(CoordinatorAddressError) {
    guard let components = URLComponents(string: string), components.scheme?.lowercased() == "http" else {
      throw .notHTTP
    }
    guard components.user == nil, components.password == nil, components.query == nil,
      components.fragment == nil, components.path.isEmpty || components.path == "/"
    else { throw .notABaseURL }
    let host = components.percentEncodedHost ?? ""
    guard let literal = AddressLiteral(urlHost: host) else { throw .notAnAddressLiteral(host) }
    guard literal.isOneHost else { throw .notAUnicastAddress(host) }
    guard components.port.map(Self.ports.contains) ?? true else { throw .portOutOfRange }
    var base = URLComponents()
    base.scheme = "http"
    base.percentEncodedHost = host
    base.port = components.port
    guard let url = base.url else { throw .notABaseURL }
    self.url = url
    isLoopback = literal.isLoopback
  }

  /// The TCP ports a coordinator can listen on.
  static let ports = 1...65535
}

public enum CoordinatorAddressError: Error, Equatable, Sendable, CustomStringConvertible {
  /// Not an `http` URL: the coordinator serves plain HTTP, and sessions carry the security.
  case notHTTP
  /// Credentials, a path, a query or a fragment: the address is a scheme, a host and a port.
  case notABaseURL
  /// The host is not an IP address literal: a name, `localhost` among them, or a form readers disagree on.
  case notAnAddressLiteral(String)
  /// The host is an IP address no coordinator listens on: unspecified, multicast, broadcast, or an IPv4 address
  /// written as IPv6.
  case notAUnicastAddress(String)
  /// A port outside 1 to 65535.
  case portOutOfRange

  public var description: String {
    switch self {
    case .notHTTP: "the coordinator address must be an http:// URL"
    case .notABaseURL: "the coordinator address must be only a scheme, a host and a port"
    case .notAnAddressLiteral(let host):
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: "
        + "\(host.isEmpty ? "no host" : host) is not one (names, localhost among them, are refused)"
    case .notAUnicastAddress(let host):
      "the coordinator must be named by the address of one host: \(host) is an unspecified, multicast, broadcast "
        + "or IPv4-mapped address"
    case .portOutOfRange: "the coordinator's port must be 1 to 65535"
    }
  }
}

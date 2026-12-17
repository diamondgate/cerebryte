import Darwin
import Foundation

/// Where the worker reaches the coordinator: plain HTTP to a loopback address literal on the worker's own host.
/// Every request is a signed object, so the address carries no authority; keeping the coordinator on the same host
/// keeps cleartext payloads and unauthenticated replies off the network until encrypted sessions exist.
public struct CoordinatorAddress: Equatable, Sendable {
  /// The coordinator's own default address.
  public static let standard = "http://127.0.0.1:23732"

  public let url: URL

  public init(_ string: String) throws(CoordinatorAddressError) {
    guard let components = URLComponents(string: string), components.scheme?.lowercased() == "http" else {
      throw .notHTTP
    }
    guard components.user == nil, components.password == nil, components.query == nil,
      components.fragment == nil, components.path.isEmpty || components.path == "/"
    else { throw .notABaseURL }
    let host = components.percentEncodedHost ?? ""
    guard Self.isLoopback(host) else { throw .notLoopback(host) }
    var base = URLComponents()
    base.scheme = "http"
    base.percentEncodedHost = host
    base.port = components.port
    guard let url = base.url else { throw .notABaseURL }
    self.url = url
  }

  /// An IPv4 literal in 127.0.0.0/8 in full dotted form, or the IPv6 literal `::1`. Names, shortened or numeric
  /// forms, zone ids and IPv4-mapped addresses are not taken.
  static func isLoopback(_ host: String) -> Bool {
    var ipv4 = in_addr()
    if inet_pton(AF_INET, host, &ipv4) == 1 {
      return UInt32(bigEndian: ipv4.s_addr) >> 24 == 127
    }
    guard host.hasPrefix("["), host.hasSuffix("]") else { return false }
    var ipv6 = in6_addr()
    guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ipv6) == 1 else { return false }
    let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
    return bytes == Array(repeating: 0, count: 15) + [1]
  }
}

public enum CoordinatorAddressError: Error, Equatable, Sendable, CustomStringConvertible {
  /// Not an `http` URL: the coordinator serves plain HTTP on its host's loopback interface.
  case notHTTP
  /// Credentials, a path, a query or a fragment: the address is a scheme, a host and a port.
  case notABaseURL
  /// The host is not a loopback address literal; until encrypted sessions exist the worker reaches only a
  /// coordinator on its own host.
  case notLoopback(String)

  public var description: String {
    switch self {
    case .notHTTP: "the coordinator address must be an http:// URL"
    case .notABaseURL: "the coordinator address must be only a scheme, a host and a port"
    case .notLoopback(let host):
      "the coordinator must be on this host: \(host.isEmpty ? "no host" : host) is not a loopback address "
        + "(use 127.0.0.1 or [::1])"
    }
  }
}

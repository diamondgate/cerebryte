import Darwin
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
    guard let literal = AddressLiteral(host) else { throw .notAnAddressLiteral(host) }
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

/// An IP address as a URL's host writes it: an IPv4 address in full dotted decimal, or an IPv6 address in
/// brackets. Shortened, numeric, hexadecimal and zero-padded IPv4 forms are not taken, since readers disagree on
/// what they mean, nor is a zone id, which names one of this host's interfaces rather than where an address is.
private enum AddressLiteral {
  case ipv4([UInt8])
  case ipv6([UInt8])

  init?(_ host: String) {
    if let bytes = Self.ipv4(host) {
      self = .ipv4(bytes)
      return
    }
    guard host.hasPrefix("["), host.hasSuffix("]"), !host.contains("%") else { return nil }
    var ipv6 = in6_addr()
    guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ipv6) == 1 else { return nil }
    self = .ipv6(withUnsafeBytes(of: ipv6) { Array($0) })
  }

  private static func ipv4(_ host: String) -> [UInt8]? {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var bytes: [UInt8] = []
    for part in parts {
      guard !part.isEmpty, part.count <= 3, part.allSatisfy({ ("0"..."9").contains($0) }),
        part == "0" || part.first != "0", let value = UInt8(part)
      else { return nil }
      bytes.append(value)
    }
    return bytes
  }

  var isLoopback: Bool {
    switch self {
    case .ipv4(let bytes): bytes[0] == 127
    case .ipv6(let bytes): bytes == Array(repeating: 0, count: 15) + [1]
    }
  }

  /// Whether the address names one host a coordinator could listen on: not unspecified ("this network", 0.0.0.0/8
  /// or `::`), multicast or the IPv4 broadcast address. An IPv4 address embedded in IPv6, mapped or compatible, is
  /// to be written as the IPv4 address it is.
  var isOneHost: Bool {
    switch self {
    case .ipv4(let bytes):
      return bytes[0] != 0 && !(224...239).contains(bytes[0]) && bytes != [255, 255, 255, 255]
    case .ipv6(let bytes):
      if isLoopback { return true }
      let embedsIPv4 =
        bytes.prefix(10).allSatisfy { $0 == 0 }
        && (bytes[10...11] == [0, 0] || bytes[10...11] == [0xff, 0xff])
      return bytes[0] != 0xff && !embedsIPv4
    }
  }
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

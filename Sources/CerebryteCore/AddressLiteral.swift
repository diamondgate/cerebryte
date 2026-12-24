#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// An IP address written literally: an IPv4 address in full dotted decimal, or an IPv6 address. Shortened, numeric,
/// hexadecimal and zero-padded IPv4 forms are not taken, since readers disagree on what they mean, nor is a zone id,
/// which names one of this host's interfaces rather than where an address is. A client names its coordinator, and the
/// coordinator chooses where it listens, by these same rules.
public enum AddressLiteral: Equatable, Sendable {
  case ipv4([UInt8])
  case ipv6([UInt8])

  /// `address` as a listener is given it: an IPv4 address, or an IPv6 address without brackets.
  public init?(_ address: String) {
    if let bytes = Self.ipv4(address) {
      self = .ipv4(bytes)
    } else if let bytes = Self.ipv6(address) {
      self = .ipv6(bytes)
    } else {
      return nil
    }
  }

  /// `host` as a URL's host writes it: an IPv4 address, or an IPv6 address in brackets.
  public init?(urlHost host: String) {
    if let bytes = Self.ipv4(host) {
      self = .ipv4(bytes)
      return
    }
    guard host.hasPrefix("["), host.hasSuffix("]"), let bytes = Self.ipv6(String(host.dropFirst().dropLast()))
    else { return nil }
    self = .ipv6(bytes)
  }

  private static func ipv4(_ text: String) -> [UInt8]? {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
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

  private static func ipv6(_ text: String) -> [UInt8]? {
    guard !text.contains("%") else { return nil }
    var address = in6_addr()
    guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
    return withUnsafeBytes(of: address) { Array($0) }
  }

  public var isLoopback: Bool {
    switch self {
    case .ipv4(let bytes): bytes[0] == 127
    case .ipv6(let bytes): bytes == Array(repeating: 0, count: 15) + [1]
    }
  }

  /// Whether the address is the unspecified one, `0.0.0.0` or `::`, which a listener binds on every interface.
  public var isUnspecified: Bool {
    switch self {
    case .ipv4(let bytes), .ipv6(let bytes): bytes.allSatisfy { $0 == 0 }
    }
  }

  /// Whether the address names one host a coordinator could listen on: not unspecified ("this network", 0.0.0.0/8
  /// or `::`), multicast or the IPv4 broadcast address. An IPv4 address embedded in IPv6, mapped or compatible, is
  /// to be written as the IPv4 address it is.
  public var isOneHost: Bool {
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

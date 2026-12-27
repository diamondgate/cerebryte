#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The addresses this host's interfaces hold, as getifaddrs reads them: those a listener can be bound to, and the
/// broadcast addresses, which say why an address none holds is refused.
public struct InterfaceAddresses: Equatable, Sendable {
  /// The addresses of the interfaces that are up, but an IPv6 address with a zone, such as a link-local one, which is
  /// bound only with its zone id.
  public let held: [AddressLiteral]
  /// The broadcast addresses of the interfaces that broadcast: on a /32, the interface's own address.
  public let broadcast: [AddressLiteral]

  public init(held: [AddressLiteral], broadcast: [AddressLiteral]) {
    self.held = held
    self.broadcast = broadcast
  }

  /// The addresses as the interfaces hold them now; none when they cannot be read, so nothing is taken as held.
  public static func ofThisHost() -> InterfaceAddresses {
    read() ?? InterfaceAddresses(held: [], broadcast: [])
  }

  /// The addresses as the interfaces hold them now; nil when they cannot be read, for a caller that must tell that
  /// apart from holding none.
  public static func read() -> InterfaceAddresses? {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return nil }
    defer { freeifaddrs(first) }
    var held: [AddressLiteral] = []
    var broadcast: [AddressLiteral] = []
    var next = first
    while let entry = next {
      next = entry.pointee.ifa_next
      let flags = entry.pointee.ifa_flags
      if flags & UInt32(IFF_UP) != 0, let address = literal(entry.pointee.ifa_addr) {
        held.append(address)
      }
      // The same field is a point-to-point interface's peer: only an interface that broadcasts has a broadcast address.
      if flags & UInt32(IFF_BROADCAST) != 0, let address = literal(broadcastAddress(of: entry.pointee)) {
        broadcast.append(address)
      }
    }
    return InterfaceAddresses(held: held, broadcast: broadcast)
  }

  private static func broadcastAddress(of entry: ifaddrs) -> UnsafeMutablePointer<sockaddr>? {
    #if canImport(Darwin)
      entry.ifa_dstaddr
    #else
      entry.ifa_ifu.ifu_broadaddr
    #endif
  }

  /// The IPv4 or IPv6 address at `address`; nil for any other family, and for an IPv6 address with a zone.
  private static func literal(_ address: UnsafeMutablePointer<sockaddr>?) -> AddressLiteral? {
    guard let address else { return nil }
    switch Int32(address.pointee.sa_family) {
    case AF_INET:
      let ipv4 = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self)
      return .ipv4(withUnsafeBytes(of: ipv4.sin_addr) { Array($0) })
    case AF_INET6:
      let ipv6 = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self)
      guard ipv6.sin6_scope_id == 0 else { return nil }
      return .ipv6(withUnsafeBytes(of: ipv6.sin6_addr) { Array($0) })
    default:
      return nil
    }
  }
}

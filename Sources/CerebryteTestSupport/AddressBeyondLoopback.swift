#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// An address of one of this host's own interfaces beyond loopback, as `serve --host` takes it (an IPv6 address
/// without brackets), for a test that listens beyond loopback; nil on a host with none, where such a test is skipped.
/// An IPv4 address is preferred. A link-local IPv6 address is left out: it is bound only with a zone id, which the
/// listener refuses. Read from getifaddrs each time, so it is an address the host holds now.
public func addressBeyondLoopback() -> String? {
  var first: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&first) == 0 else { return nil }
  defer { freeifaddrs(first) }
  var ipv6: String?
  var next = first
  while let entry = next {
    next = entry.pointee.ifa_next
    guard let address = entry.pointee.ifa_addr else { continue }
    switch Int32(address.pointee.sa_family) {
    case AF_INET:
      var bytes = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self).sin_addr
      if let host = written(AF_INET, &bytes), !host.hasPrefix("127.") { return host }
    case AF_INET6:
      var bytes = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self).sin6_addr
      if ipv6 == nil, let host = written(AF_INET6, &bytes), host != "::1",
        !host.lowercased().hasPrefix("fe80:")
      {
        ipv6 = host
      }
    default:
      continue
    }
  }
  return ipv6
}

/// The address at `bytes`, of `family`, as inet_ntop writes it.
private func written(_ family: Int32, _ bytes: UnsafeMutableRawPointer) -> String? {
  var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
  guard inet_ntop(family, bytes, &text, socklen_t(text.count)) != nil else { return nil }
  return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

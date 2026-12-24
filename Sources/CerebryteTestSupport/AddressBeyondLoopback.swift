import CerebryteCore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// An address of one of this host's own interfaces beyond loopback, as `serve --host` takes it (an IPv6 address
/// without brackets), for a test that listens beyond loopback; nil on a host with none, where such a test is skipped.
/// An IPv4 address is preferred. It is one the listener takes: held by an interface that is up, and not link-local,
/// which is bound only with a zone id. Read from getifaddrs each time, so it is an address the host holds now.
public func addressBeyondLoopback() -> String? {
  let held = InterfaceAddresses.ofThisHost().held.filter { !$0.isLoopback }
  return (held.first { if case .ipv4 = $0 { true } else { false } } ?? held.first).flatMap(written)
}

/// The broadcast address of a network this host is on, as `serve --host` would be given it; nil on a host with none.
public func broadcastAddressOfThisHost() -> String? {
  InterfaceAddresses.ofThisHost().broadcast.first.flatMap(written)
}

/// `address` as inet_ntop writes it.
private func written(_ address: AddressLiteral) -> String? {
  let (family, bytes): (Int32, [UInt8]) =
    switch address {
    case .ipv4(let bytes): (AF_INET, bytes)
    case .ipv6(let bytes): (AF_INET6, bytes)
    }
  var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
  let wrote = bytes.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &text, socklen_t(text.count)) != nil }
  guard wrote else { return nil }
  return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

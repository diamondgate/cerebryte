import CerebryteCore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Where the scrape listener listens: a literal loopback address and a port, written `127.0.0.1:9464`, or
/// `[::1]:9464` for IPv6. The check is the listener's own: it stays on loopback whatever the control API's listener
/// is later allowed to bind.
public struct ScrapeAddress: Equatable, Sendable, CustomStringConvertible {
  public let host: String
  public let port: Int

  /// Why an address was refused.
  public enum Refusal: Error, Equatable, CustomStringConvertible {
    /// Not `address:port`, or `[address]:port` for IPv6.
    case malformed(String)
    /// The address is not a literal loopback address.
    case notLoopback(String)
    /// The port is not a number from 1 to 65535.
    case portOutOfRange(String)

    /// Why, without what was given.
    public var reason: String {
      switch self {
      case .malformed: "write a loopback address and a port, as 127.0.0.1:9464 or [::1]:9464"
      case .notLoopback:
        "the scrape listener listens on a literal loopback address only, in 127.0.0.0/8 or ::1"
      case .portOutOfRange: "its port must be from 1 to 65535"
      }
    }

    public var description: String {
      switch self {
      case .malformed(let text), .notLoopback(let text), .portOutOfRange(let text):
        "--metrics-listen is \(text); \(reason)"
      }
    }
  }

  /// The address `text` writes, refused unless its host is a literal loopback address and its port is from 1 to
  /// 65535.
  public init(parsing text: String) throws(Refusal) {
    let host: Substring
    let port: Substring
    if text.hasPrefix("[") {
      guard let close = text.firstIndex(of: "]"), text[close...].hasPrefix("]:"),
        text[..<close].contains(":")
      else { throw .malformed(text) }
      host = text[text.index(after: text.startIndex)..<close]
      port = text[text.index(close, offsetBy: 2)...]
    } else {
      guard let colon = text.firstIndex(of: ":"), !text[text.index(after: colon)...].contains(":") else {
        throw .malformed(text)
      }
      host = text[..<colon]
      port = text[text.index(after: colon)...]
    }
    guard LoopbackAddress.isLiteral(String(host)) else { throw .notLoopback(text) }
    guard (1...5).contains(port.count), port.allSatisfy({ ("0"..."9").contains($0) }), let number = Int(port),
      (1...65_535).contains(number)
    else { throw .portOutOfRange(text) }
    try self.init(host: String(host), port: number)
  }

  /// Port 0 binds any free port: for tests, which read the port the listener reports.
  init(host: String, port: Int) throws(Refusal) {
    guard LoopbackAddress.isLiteral(host) else { throw .notLoopback(host) }
    guard (0...65_535).contains(port) else { throw .portOutOfRange("\(host):\(port)") }
    self.host = host
    self.port = port
  }

  /// Whether a listener here would contend for its socket with one on `otherHost` and `otherPort`: the same port,
  /// and the same address however it is written, or a wildcard address on either side, which takes the port on
  /// every address of its family, and on a dual-stack host of both.
  public func collides(withHost otherHost: String, port otherPort: Int) -> Bool {
    guard port == otherPort else { return false }
    guard let mine = Self.bytes(of: host), let theirs = Self.bytes(of: otherHost) else {
      return host == otherHost
    }
    return mine == theirs || Self.isWildcard(mine) || Self.isWildcard(theirs)
  }

  /// The address `text` writes literally, in network order; nil for anything else, a name among them.
  private static func bytes(of text: String) -> [UInt8]? {
    var four = in_addr()
    if inet_pton(AF_INET, text, &four) == 1 { return withUnsafeBytes(of: &four) { Array($0) } }
    var six = in6_addr()
    if inet_pton(AF_INET6, text, &six) == 1 { return withUnsafeBytes(of: &six) { Array($0) } }
    return nil
  }

  private static func isWildcard(_ address: [UInt8]) -> Bool { address.allSatisfy { $0 == 0 } }

  public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
}

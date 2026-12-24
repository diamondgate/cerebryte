import CerebryteCore

extension CoordinatorServer {
  /// Where the control API's listener listens, as `serve --host` gives it: one IP address of this host, written
  /// literally, by the rules a client names its coordinator by (``AddressLiteral``). A loopback address keeps the
  /// listener to this host; any other address of one host is a single interface beyond it. Nothing else is bound: no
  /// wildcard, which would listen on every interface, including ones nobody meant, and no name, which says nothing of
  /// the interface it would be. It must be an address an interface of this host that is up holds, and no network's
  /// broadcast address, so a host the listener would bind to and hear nothing on is refused before anything starts.
  /// Sessions are required wherever it listens, so where it listens changes who can reach it, never what it answers
  /// outside a session, and nothing is judged by a caller's address.
  public struct ListenerHost: Equatable, Sendable {
    /// What a listener on the host reaches: `loopback`, this host alone, or `direct`, one interface beyond it. The
    /// `scope` of `listener_started`.
    public enum Scope: String, Sendable {
      case loopback, direct
    }

    public let host: String
    public let scope: Scope

    /// `host`, checked against the addresses `interfaces` hold: this host's, as they are now, unless told otherwise.
    public init(_ host: String, interfaces: InterfaceAddresses = .ofThisHost()) throws(RefusedHost) {
      guard let literal = AddressLiteral(host) else {
        let unzoned = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let reason: RefusedHost.Reason =
          host.contains("%") && AddressLiteral(String(unzoned)) != nil ? .zoneID : .notAnAddressLiteral
        throw RefusedHost(host: host, reason: reason)
      }
      guard !literal.isUnspecified else { throw RefusedHost(host: host, reason: .everyInterface) }
      guard literal.isOneHost else { throw RefusedHost(host: host, reason: .notOneHost) }
      // Held first: an address on a /32, whose interface gives it as its own broadcast address, is unicast all the
      // same, and a network's broadcast address is never an interface's own. The list only names the refusal.
      guard interfaces.held.contains(literal) else {
        throw RefusedHost(host: host, reason: interfaces.broadcast.contains(literal) ? .broadcast : .notHeld)
      }
      self.host = host
      scope = literal.isLoopback ? .loopback : .direct
    }
  }

  /// A host the coordinator will not listen on, and why: refused before anything starts.
  public struct RefusedHost: Error, Equatable, CustomStringConvertible {
    public enum Reason: Equatable, Sendable {
      /// A name, `localhost` among them, or a form of an address that readers disagree on, or one in brackets.
      case notAnAddressLiteral
      /// An address with a zone id, which names an interface of this host rather than an address on it.
      case zoneID
      /// `0.0.0.0` or `::`, which would listen on every interface.
      case everyInterface
      /// Not the address of one host: in 0.0.0.0/8, multicast, the IPv4 broadcast address, or an IPv4 address written
      /// as IPv6.
      case notOneHost
      /// The broadcast address of one of this host's networks, which every host on it hears, held by no interface.
      case broadcast
      /// An address no interface of this host that is up holds, or a link-local one, which it holds only with a zone.
      case notHeld
    }

    public let host: String
    public let reason: Reason

    public init(host: String, reason: Reason) {
      self.host = host
      self.reason = reason
    }

    public var description: String {
      switch reason {
      case .notAnAddressLiteral:
        "--host is \(host.isEmpty ? "empty" : host); give one IP address of this Mac, written out, such as "
          + "127.0.0.1, ::1 or 192.0.2.10: names, localhost among them, are refused"
      case .zoneID:
        "--host is \(host); an address with a zone id is refused: give one that needs none"
      case .everyInterface:
        "--host is \(host), which listens on every interface; give the one address of this Mac to listen on"
      case .notOneHost:
        "--host is \(host), which is not the address of one host: multicast and broadcast addresses, 0.0.0.0/8 "
          + "and IPv4 addresses written as IPv6 are refused"
      case .broadcast:
        "--host is \(host), the broadcast address of a network of this Mac; give the Mac's own address on it"
      case .notHeld:
        "--host is \(host), which no interface of this Mac holds: give the address of an interface that is up, "
          + "other than a link-local one, which needs a zone id"
      }
    }
  }
}

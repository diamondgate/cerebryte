/// Identifies the wire layout and cryptographic suite a message uses.
///
/// Both values are carried inside signed bytes and are never negotiated:
/// senders use what the roster names, verifiers accept from the floor up
/// (see docs/protocol.md).
public struct ProtocolVersion: Sendable, Hashable, Comparable {
  public let major: Int
  public let minor: Int

  public init(major: Int, minor: Int) {
    self.major = major
    self.minor = minor
  }

  public static let current = ProtocolVersion(major: 1, minor: 0)

  public static func < (lhs: ProtocolVersion, rhs: ProtocolVersion) -> Bool {
    (lhs.major, lhs.minor) < (rhs.major, rhs.minor)
  }
}

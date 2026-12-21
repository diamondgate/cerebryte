/// Addresses a listener may bind while it serves this host alone.
public enum LoopbackAddress {
  /// Whether `host` is a loopback address written literally: `::1`, or `127.` and three more parts in plain decimal
  /// from 0 to 255 without leading zeros. A name, `localhost` among them, is not: what it resolves to is not this
  /// check's to know.
  public static func isLiteral(_ host: String) -> Bool {
    if host == "::1" { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0] == "127" else { return false }
    return parts.allSatisfy { part in
      guard !part.isEmpty, part.count <= 3, part.allSatisfy({ ("0"..."9").contains($0) }),
        part == "0" || part.first != "0", let value = Int(part)
      else { return false }
      return value <= 255
    }
  }
}

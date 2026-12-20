/// A node id used as a label value. Only a node of the roster is named this way; `other` is reserved for the
/// samples that fall past a family's cap on distinct nodes.
public struct MetricNodeID: Hashable, Sendable {
  /// The roster's token length limit.
  public static let maximumLength = 255

  /// The value samples are counted under once a family holds its maximum of distinct nodes.
  static let overflow = MetricNodeID(unchecked: "other")

  public let text: String

  /// Nil unless `text` is a roster token (1 to 255 bytes of printable ASCII without spaces; the rule of
  /// `Token` in `CerebryteProtocol`, which this target does not depend on), and not `other`.
  public init?(_ text: String) {
    guard (1...Self.maximumLength).contains(text.utf8.count), text != "other",
      text.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
    else { return nil }
    self.text = text
  }

  private init(unchecked text: String) { self.text = text }
}

/// One label value, either a case of a compiled enum or a node id. Nothing else can be made into one, so no
/// string a request carries becomes a label value.
public struct LabelValue: Hashable, Sendable {
  enum Kind: Hashable, Sendable { case enumeration, node, family }

  let text: String
  let kind: Kind

  public init<E: MetricLabelEnum>(_ value: E) {
    text = value.rawValue
    kind = .enumeration
  }

  public init(node: MetricNodeID) {
    text = node.text
    kind = .node
  }

  init(family: MetricFamily) {
    text = family.name
    kind = .family
  }
}

/// One label of a family and the values it may take.
public struct LabelSpec: Hashable, Sendable {
  enum Domain: Hashable, Sendable {
    case values(Set<String>)
    case node
    /// The name of a family of the catalogue.
    case family
  }

  public let name: String
  let domain: Domain

  static func enumeration<E: MetricLabelEnum>(_ name: String, _ type: E.Type) -> LabelSpec {
    LabelSpec(name: name, domain: .values(Set(E.allCases.map(\.rawValue))))
  }

  static let node = LabelSpec(name: "node", domain: .node)
  static let family = LabelSpec(name: "family", domain: .family)

  var isNode: Bool { domain == .node }
}

/// Which provider and model answer one kind of use.
public struct Route: Codable, Equatable, Sendable {
  public var name: String
  public var provider: String
  public var model: String
  public var effort: String
  /// The name of the route to try when this one's provider cannot answer.
  public var fallback: String?

  public init(name: String, provider: String, model: String, effort: String, fallback: String? = nil) {
    self.name = name
    self.provider = provider
    self.model = model
    self.effort = effort
    self.fallback = fallback
  }
}

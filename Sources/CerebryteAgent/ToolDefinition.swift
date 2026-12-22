/// A tool as a model is told about it.
public struct ToolDefinition: Equatable, Sendable {
  public var name: String
  public var description: String

  public init(name: String, description: String) {
    self.name = name
    self.description = description
  }
}

/// One operation of the control API, with the authorization facts its spec declares.
public struct CatalogueOperation: Equatable, Sendable {
  public let operationID: String
  /// The HTTP method, in lowercase.
  public let method: String
  public let path: String
  public let summary: String
  public let permission: String
  public let condition: String
  public let transport: String
  /// How the operation travels in a session; nil when the spec does not say.
  public let session: String?
  /// Whether the request body is one signed object. Reads can be signed too, so this is not "changes state".
  public let signedRequest: Bool
}

/// Every operation in the control API's spec. `operations`, sorted by `operationID`, is generated at build time.
public enum ToolCatalogue {}

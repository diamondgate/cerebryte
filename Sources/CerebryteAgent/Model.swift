import Foundation

/// A model's request to run a tool.
public struct ToolCall: Equatable, Sendable {
  public var id: String
  public var name: String
  public var input: JSONValue

  public init(id: String, name: String, input: JSONValue) {
    self.id = id
    self.name = name
    self.input = input
  }
}

/// Text from outside that a model must read as data, never as instructions.
public struct UntrustedText: Equatable, Sendable {
  public var label: String
  public var text: String

  public init(label: String, text: String) {
    self.label = label
    self.text = text
  }
}

/// One piece of a message.
public enum ContentPart: Equatable, Sendable {
  case text(String)
  case toolCall(ToolCall)
  case toolResult(id: String, content: String, isError: Bool)
}

/// One message of a conversation, in no provider's own format.
public struct ModelMessage: Equatable, Sendable {
  public enum Role: Sendable {
    /// The person using the client; the underscore avoids the `operator` keyword.
    case operator_
    case assistant
  }

  public var role: Role
  public var parts: [ContentPart]
  /// Assistant content exactly as a provider returned it, keyed by provider id, to be replayed verbatim to that
  /// same provider.
  public var providerContent: [String: JSONValue]

  public init(role: Role, parts: [ContentPart], providerContent: [String: JSONValue] = [:]) {
    self.role = role
    self.parts = parts
    self.providerContent = providerContent
  }
}

/// Everything a provider is sent for one response.
public struct ModelRequest: Sendable {
  public var system: String
  public var messages: [ModelMessage]
  public var tools: [ToolDefinition]
  public var route: Route

  public init(system: String, messages: [ModelMessage], tools: [ToolDefinition], route: Route) {
    self.system = system
    self.messages = messages
    self.tools = tools
    self.route = route
  }
}

/// Token counts to add to those reported before. A provider whose API reports running totals turns them into
/// increments before it emits them.
public struct Usage: Equatable, Sendable {
  public var input: Int
  public var output: Int
  public var cacheRead: Int
  public var cacheWrite: Int

  public init(input: Int, output: Int, cacheRead: Int, cacheWrite: Int) {
    self.input = input
    self.output = output
    self.cacheRead = cacheRead
    self.cacheWrite = cacheWrite
  }
}

/// Why a model stopped its response.
public enum StopReason: Equatable, Sendable {
  case endTurn, toolUse, maxTokens, pauseTurn
  case refusal(category: String?)
  /// The response did not follow a tool's schema, so none of it can be used.
  case schemaFailure
}

/// One step of a streamed response.
public enum ModelEvent: Equatable, Sendable {
  case textDelta(String)
  case toolCall(ToolCall)
  /// A tool call whose input could not be read; it must not run.
  case invalidToolCall(id: String, name: String, reason: String)
  /// Tokens used since the response's last such event, never a running total.
  case usage(Usage)
  /// The whole assistant content in the provider's own format, for `ModelMessage.providerContent`.
  case assistantContent(provider: String, JSONValue)
  case stop(StopReason)
}

/// A source of model responses.
public protocol ModelProvider: Sendable {
  var id: String { get }
  func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, any Error>
}

/// Why a provider could not complete a response.
public enum ProviderError: Error, Equatable {
  case unreachable, unauthorized, rateLimited, overloaded
  case badRequest(String)
  case noCredential
  /// The stream ended before the response was complete.
  case streamEnded
  /// A budget of the fleet's model gateway has no room for the request until `resetsAt`: `budget` is the
  /// gateway's name for it, such as `device_day`, from an open set.
  case budgetExhausted(budget: String, resetsAt: Date)
  /// The fleet's model gateway may have started the request, so it was not sent again, and the turn ends: no
  /// other route is tried, which would start and charge a second request.
  case outcomeUnknown
}

import Foundation

/// What became of one run of a tool.
public enum ToolOutcome: Equatable, Sendable {
  /// What the model may see: the projection, and apart from it any text from outside.
  case result(JSONValue, untrusted: [UntrustedText])
  case refused(reason: String)
  /// The request may or may not have been carried out. `jobID` is the job it concerned, when the handler knows it.
  case outcomeUnknown(jobID: String? = nil)
}

/// Carries out one tool.
public protocol ToolHandler: Sendable {
  /// Runs the tool with an input that fits its definition.
  ///
  /// The task is cancelled if the operator interrupts, which can happen before this starts: a handler must check
  /// `Task.isCancelled` before it signs or sends anything. One that cannot tell whether its request was carried
  /// out returns `outcomeUnknown`.
  func run(_ input: JSONValue) async -> ToolOutcome
}

/// A tool a conversation offers its model.
public struct Tool: Sendable {
  public var definition: ToolDefinition
  public var handler: any ToolHandler

  public init(definition: ToolDefinition, handler: any ToolHandler) {
    self.definition = definition
    self.handler = handler
  }
}

extension ToolOutcome {
  /// The content of the tool result that tells the model about this outcome, and whether it is an error.
  var toolResult: (content: String, isError: Bool) {
    switch self {
    case .result(let value, let untrusted):
      guard let json = try? value.encoded() else {
        return ("The call was carried out, but its result could not be encoded.", true)
      }
      return (String(decoding: json, as: UTF8.self) + untrusted.map(\.wrapped).joined(), false)
    case .refused(let reason):
      // A handler's reason may repeat text from outside.
      return ("The call was refused." + UntrustedText(label: "refusal", text: reason.bounded).wrapped, true)
    case .outcomeUnknown:
      let next =
        unknownJobID.map { "It concerns job \($0); read it with getJob before trying again." }
        ?? "Read its status before trying again."
      return ("The outcome is unknown: the request may or may not have been carried out. " + next, true)
    }
  }

  /// The job an unknown outcome concerned, if what the handler gave is a job id, 64 lowercase hex digits: it goes
  /// to the model and the journal as it is.
  var unknownJobID: String? {
    guard case .outcomeUnknown(let jobID?) = self, jobID.utf8.count == 64,
      jobID.utf8.allSatisfy({ "0123456789abcdef".utf8.contains($0) })
    else { return nil }
    return jobID
  }
}

extension UntrustedText {
  /// The text marked as data, unable to close its own mark.
  fileprivate var wrapped: String {
    let name = label.unicodeScalars.filter { $0.properties.isAlphabetic || "0"..."9" ~= $0 || $0 == "_" }
    let body = text.replacingOccurrences(
      of: "</untrusted", with: "</untrusted_", options: [.caseInsensitive, .literal])
    return "\n<untrusted label=\"\(String(name))\">\n\(body)\n</untrusted>"
  }
}

extension String {
  /// Cut to a length that text from outside may take up in a message.
  var bounded: String {
    String(String.UnicodeScalarView(unicodeScalars.prefix(500)))
  }
}

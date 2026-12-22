/// One event of a `text/event-stream` response.
public struct ServerSentEvent: Equatable, Sendable {
  public var event: String
  public var data: String

  public init(event: String, data: String) {
    self.event = event
    self.data = data
  }
}

/// Puts a stream's lines together into events. The lines come from the network, so their size is bounded.
public struct ServerSentEventParser: Sendable {
  /// The most bytes one line, or all the data of one event, may have.
  static let maxBytes = 1 << 20

  private var event = ""
  private var data: [Substring] = []
  private var dataBytes = 0

  public init() {}

  /// Takes the next line and returns the event that it ends.
  ///
  /// Each call is one line with its terminator removed. The caller splits the stream on CRLF, LF or CR, each
  /// counted as a single terminator, and strips one leading byte order mark from the stream. Every line has to
  /// be fed, the empty ones too: an empty line is what ends an event.
  public mutating func feed(_ line: String) throws(ProviderError) -> ServerSentEvent? {
    guard line.utf8.count <= Self.maxBytes else { throw .malformedStream("line too long") }
    // By scalar, since a carriage return and a line feed make one `Character`.
    var scalars = line[...].unicodeScalars
    if scalars.last == "\r" { scalars.removeLast() }
    if scalars.isEmpty { return dispatch() }

    let colon = scalars.firstIndex(of: ":")
    let field = Substring(scalars[..<(colon ?? scalars.endIndex)])
    var value = colon.map { scalars[scalars.index(after: $0)...] } ?? Substring().unicodeScalars
    if value.first == " " { value.removeFirst() }
    // A comment has an empty field name, and so falls through with the fields that are not used here.
    switch field {
    case "event": event = String(Substring(value))
    case "data":
      let text = Substring(value)
      // One more for the line feed that joins it to the next.
      dataBytes += text.utf8.count + 1
      guard dataBytes <= Self.maxBytes else { throw .malformedStream("event too large") }
      data.append(text)
    default: break
    }
    return nil
  }

  /// The event the lines so far make; nil when none of them had data.
  private mutating func dispatch() -> ServerSentEvent? {
    defer {
      event = ""
      data = []
      dataBytes = 0
    }
    guard !data.isEmpty else { return nil }
    return ServerSentEvent(event: event.isEmpty ? "message" : event, data: data.joined(separator: "\n"))
  }
}

extension ProviderError {
  /// A response that is not the stream the API documents. The reason is one of this library's own sentences,
  /// never text from the network.
  static func malformedStream(_ reason: StaticString) -> ProviderError {
    .badRequest("malformed stream: \(reason)")
  }
}

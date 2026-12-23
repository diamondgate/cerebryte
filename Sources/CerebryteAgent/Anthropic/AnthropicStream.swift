import Foundation

/// Puts the events of a Messages API stream together into ``ModelEvent``s
/// (https://platform.claude.com/docs/en/build-with-claude/streaming, retrieved 2026-12-21). One assembler reads
/// one response. Text and token counts are passed on as they arrive. Tool calls and the response's content are
/// held until `message_stop`, because what follows them can still take them back; a stream that ends before it
/// yields neither.
///
/// The stream is from the network, so what is kept of it is bounded and anything out of place is refused.
public struct AnthropicStreamAssembler: Sendable {
  static let maxBlocks = 256
  /// The most bytes the deltas of one block may add up to.
  static let maxBlockBytes = 4 << 20
  /// The most bytes the blocks of one response may add up to: the data that starts each, and their deltas.
  static let maxResponseBytes = 16 << 20
  /// Far above any real count, and low enough that adding counts up cannot overflow.
  private static let maxTokenCount: Int64 = 1 << 40
  /// The categories the API reference lists for `stop_details.category`.
  private static let refusalCategories: Set = [
    "cyber", "bio", "frontier_llm", "reasoning_extraction", "general_harms", "cryptanalysis",
  ]

  /// The stop reasons a reply can have only once every one of its blocks is closed.
  private static let wholeBlockStopReasons: Set = ["end_turn", "tool_use", "pause_turn"]

  private var isStarted = false
  private var isStopped = false
  /// Set by the first `message_delta`, after which no block may follow.
  private var isClosing = false
  private var blocks: [Block] = []
  private var open: OpenBlock?
  private var responseBytes = 0
  private var stopReason: String?
  private var stop: StopReason?
  /// The running totals already passed on.
  private var reported = Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)

  public init() {}

  public mutating func take(_ event: ServerSentEvent) throws(ProviderError) -> [ModelEvent] {
    // Read for every event, one that is then passed over included.
    let payload = try Self.payload(event.data)
    switch event.event {
    case "message_start": return try start(payload)
    case "content_block_start": try openBlock(payload, bytes: event.data.utf8.count)
    case "content_block_delta": return try delta(payload)
    case "content_block_stop": try closeBlock(payload)
    case "message_delta": return try messageDelta(payload)
    case "message_stop": return try finish()
    case "error": throw Self.error(payload)
    // `ping`, and the event types the API may add, which it says to pass over.
    default: break
    }
    return []
  }

  private static func payload(_ data: String) throws(ProviderError) -> JSONValue {
    switch object(in: data) {
    case .success(let value):
      guard case .object = value else { throw .malformedStream("data is not a JSON object") }
      return value
    case .failure(.duplicateKey): throw .malformedStream("data names a member twice")
    case .failure(.tooDeep): throw .malformedStream("data is nested too deeply")
    // A lone surrogate, too, which no string can hold.
    case .failure(.invalid): throw .malformedStream("data is not valid JSON")
    }
  }

  private mutating func count(_ bytes: Int) throws(ProviderError) {
    responseBytes += bytes
    guard responseBytes <= Self.maxResponseBytes else { throw .malformedStream("response too large") }
  }

  private mutating func start(_ payload: JSONValue) throws(ProviderError) -> [ModelEvent] {
    guard !isStarted else { throw .malformedStream("a second message_start") }
    isStarted = true
    return usage(payload["message"]?["usage"])
  }

  private func requireMessage() throws(ProviderError) {
    guard isStarted, !isStopped else { throw .malformedStream("event outside a message") }
  }

  private mutating func openBlock(_ payload: JSONValue, bytes: Int) throws(ProviderError) {
    try requireMessage()
    guard !isClosing, open == nil, payload["index"] == .integer(Int64(blocks.count)) else {
      throw .malformedStream("unexpected content block")
    }
    guard blocks.count < Self.maxBlocks else { throw .malformedStream("too many blocks") }
    guard case .object(let content) = payload["content_block"], case .string(let type) = content["type"]
    else {
      throw .malformedStream("content block without a type")
    }
    if type == "tool_use" {
      guard case .string = content["id"], case .string = content["name"] else {
        throw .malformedStream("tool call without an id or a name")
      }
      guard case .object = content["input"] else {
        throw .malformedStream("tool call without an input object")
      }
      guard !blocks.contains(where: { $0.type == type && $0.content["id"] == content["id"] }) else {
        throw .malformedStream("a repeated tool call id")
      }
    }
    try count(bytes)
    open = OpenBlock(type: type, content: content)
  }

  private func requireOpenBlock(_ payload: JSONValue) throws(ProviderError) {
    try requireMessage()
    guard !isClosing, open != nil, payload["index"] == .integer(Int64(blocks.count)) else {
      throw .malformedStream("no open content block with this index")
    }
  }

  private mutating func delta(_ payload: JSONValue) throws(ProviderError) -> [ModelEvent] {
    try requireOpenBlock(payload)
    let before = open?.bytes ?? 0
    let events = try open?.take(payload["delta"]) ?? []
    try count((open?.bytes ?? 0) - before)
    return events
  }

  private mutating func closeBlock(_ payload: JSONValue) throws(ProviderError) {
    try requireOpenBlock(payload)
    if let block = open?.closed() { blocks.append(block) }
    open = nil
  }

  /// A stop reason is final, except that a refusal replaces any other: it can arrive after a `tool_use` stop
  /// ("When a refusal arrives", build-with-claude/refusals-and-fallback), and it only takes permissions away.
  private mutating func messageDelta(_ payload: JSONValue) throws(ProviderError) -> [ModelEvent] {
    try requireMessage()
    isClosing = true
    if case .string(let reason) = payload["delta"]?["stop_reason"], reason != stopReason {
      guard stopReason == nil || reason == "refusal" else {
        throw .malformedStream("a second stop reason")
      }
      stopReason = reason
      stop = Self.stopReason(reason, details: payload["delta"]?["stop_details"])
    }
    return usage(payload["usage"])
  }

  /// A block still open here was cut off. The API says not to send it back, so it is left out, apart from what
  /// `keptOpenBlock` keeps. After a stop reason that promises whole blocks, part of the stream was lost.
  private mutating func finish() throws(ProviderError) -> [ModelEvent] {
    try requireMessage()
    guard let stop else { throw .malformedStream("no stop reason") }
    // By the name on the wire: `stop` reads every name the client does not know as a normal end.
    if open != nil, let stopReason, Self.wholeBlockStopReasons.contains(stopReason) {
      throw .malformedStream("a block is still open")
    }
    isStopped = true
    switch stop {
    // Nothing in such a response may be run or kept.
    case .refusal, .schemaFailure:
      return [.stop(stop)]
    case .endTurn, .toolUse, .maxTokens, .pauseTurn:
      if let block = keptOpenBlock(at: stop) { blocks.append(block) }
      let kept = blocksToSendBack()
      // Only of the kept blocks: one that is discarded is never sent back.
      guard !kept.contains(where: \.lacksSignature) else {
        throw .malformedStream("thinking without a signature")
      }
      var events = kept.compactMap(\.call)
      if !kept.isEmpty {
        let content = JSONValue.array(kept.map { .object($0.content) })
        events.append(.assistantContent(provider: AnthropicRequest.providerID, content))
      }
      events.append(.stop(stop))
      return events
    }
  }

  /// What is kept of the block still open. A `fallback` block arrives whole in its start and marks what must not
  /// be sent back, closed or not. Text is kept at a normal end, which with a block open is `stop_sequence` or a
  /// stop reason added since; not when it is only whitespace, which the API may refuse and was never sent.
  private func keptOpenBlock(at stop: StopReason) -> Block? {
    guard let open else { return nil }
    let block = open.closed()
    switch open.type {
    case "fallback": return block
    case "text" where stop == .endTurn:
      guard case .string(let text) = block.content["text"],
        text.unicodeScalars.contains(where: { !$0.properties.isWhitespace })
      else { return nil }
      return block
    default: return nil
    }
  }

  /// The blocks that go back on the next turn. After a server-side fallback, "Send the turn back"
  /// (build-with-claude/refusals-and-fallback/server-side-fallback/responses) says of the blocks before the last
  /// `fallback` block: leave out `thinking`, `redacted_thinking` and `connector_text`; leave out `tool_use` and
  /// send no result for it; leave out a `server_tool_use` that has no result. The `fallback` blocks, `text` and
  /// everything after the last `fallback` block stay.
  private func blocksToSendBack() -> [Block] {
    guard let last = blocks.lastIndex(where: { $0.type == "fallback" }) else { return blocks }
    let before = blocks[..<last].filter { block in
      switch block.type {
      case "thinking", "redacted_thinking", "connector_text", "tool_use": false
      case "server_tool_use": hasResult(block)
      default: true
      }
    }
    return before + blocks[last...]
  }

  private func hasResult(_ serverToolUse: Block) -> Bool {
    guard case .string(let id) = serverToolUse.content["id"] else { return false }
    return blocks.contains { $0.content["tool_use_id"] == .string(id) }
  }

  /// The increments that `usage`'s running totals add to those passed on before.
  private mutating func usage(_ usage: JSONValue?) -> [ModelEvent] {
    func increment(_ key: String, _ total: inout Int) -> Int {
      guard case .integer(let value) = usage?[key] else { return 0 }
      let added = max(0, Int(min(value, Self.maxTokenCount)) - total)
      total += added
      return added
    }
    let added = Usage(
      input: increment("input_tokens", &reported.input),
      output: increment("output_tokens", &reported.output),
      cacheRead: increment("cache_read_input_tokens", &reported.cacheRead),
      cacheWrite: increment("cache_creation_input_tokens", &reported.cacheWrite))
    return added == Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0) ? [] : [.usage(added)]
  }

  /// The refusal's explanation is free text from outside, and is dropped.
  private static func stopReason(_ reason: String, details: JSONValue?) -> StopReason {
    switch reason {
    case "tool_use": .toolUse
    case "max_tokens", "model_context_window_exceeded": .maxTokens
    case "pause_turn": .pauseTurn
    case "refusal": .refusal(category: category(details?["category"]))
    case "schema_enforcement_failed": .schemaFailure
    // `end_turn`, `stop_sequence` and any the API adds: no tool runs after these.
    default: .endTurn
    }
  }

  private static func category(_ value: JSONValue?) -> String? {
    switch value {
    case nil, .null: nil
    case .string(let name) where refusalCategories.contains(name): name
    default: "other"
    }
  }

  private static func error(_ payload: JSONValue) -> ProviderError {
    let error = payload["error"]
    switch error?["type"] {
    case .string("overloaded_error"): return .overloaded
    case .string("rate_limit_error"): return .rateLimited
    default:
      guard case .string(let message) = error?["message"] else { return .badRequest("unknown error") }
      return .badRequest(message.bounded)
    }
  }

  /// The object that `json` spells, refused when any object in it names a member twice.
  fileprivate static func object(in json: String) -> Result<JSONValue, JSONRefusal> {
    let data = Data(json.utf8)
    do {
      try DuplicateKeyScan.check(data)
    } catch {
      return .failure(error)
    }
    guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .failure(.invalid) }
    return .success(value)
  }
}

/// A content block as it is sent back, and the event for it when it is a call to a tool of ours.
private struct Block {
  var content: [String: JSONValue]
  var call: ModelEvent?

  var type: String {
    if case .string(let type) = content["type"] { type } else { "" }
  }

  /// A thinking block without its signature, which the API refuses when it is sent back.
  var lacksSignature: Bool {
    guard type == "thinking" else { return false }
    return if case .string(let signature) = content["signature"] { signature.isEmpty } else { true }
  }
}

/// A block whose `content_block_stop` has not arrived: its start, and what its deltas have added.
private struct OpenBlock {
  let type: String
  var content: [String: JSONValue]
  var text = ""
  var thinking = ""
  var signature = ""
  var json = ""
  var bytes = 0

  init(type: String, content: [String: JSONValue]) {
    self.type = type
    self.content = content
  }

  mutating func take(_ delta: JSONValue?) throws(ProviderError) -> [ModelEvent] {
    switch delta?["type"] {
    case .string("text_delta") where type == "text":
      let piece = try add(delta?["text"], to: \.text)
      return [.textDelta(piece)]
    case .string("thinking_delta") where type == "thinking":
      _ = try add(delta?["thinking"], to: \.thinking)
    case .string("signature_delta") where type == "thinking":
      _ = try add(delta?["signature"], to: \.signature)
    // Server tools take their input this way too.
    case .string("input_json_delta") where content["input"] != nil:
      _ = try add(delta?["partial_json"], to: \.json)
    // Passing over a delta would send back a block other than the one received.
    default:
      throw .malformedStream("unexpected delta")
    }
    return []
  }

  private mutating func add(
    _ value: JSONValue?, to path: WritableKeyPath<OpenBlock, String>
  ) throws(ProviderError) -> String {
    guard case .string(let piece) = value else { throw .malformedStream("delta without its value") }
    bytes += piece.utf8.count
    guard bytes <= AnthropicStreamAssembler.maxBlockBytes else { throw .malformedStream("block too large") }
    self[keyPath: path] += piece
    return piece
  }

  /// The finished block. A tool call's input is read only now, since it arrives in pieces that need not be JSON;
  /// one that cannot be read goes back as an empty object, the API taking nothing else there.
  func closed() -> Block {
    var content = content
    for (key, added) in [("text", text), ("thinking", thinking), ("signature", signature)]
    where !added.isEmpty {
      if case .string(let start) = content[key] {
        content[key] = .string(start + added)
      } else {
        content[key] = .string(added)
      }
    }
    var problem: String?
    if !json.isEmpty {
      switch AnthropicStreamAssembler.object(in: json) {
      case .success(.object(let input)): content["input"] = .object(input)
      case .success: problem = "the input was not a JSON object"
      case .failure(.duplicateKey): problem = "the input named a member twice"
      case .failure(.tooDeep): problem = "the input was nested too deeply"
      case .failure(.invalid): problem = "the input was not valid JSON"
      }
      if problem != nil { content["input"] = .object([:]) }
    }
    guard type == "tool_use", case .string(let id) = content["id"], case .string(let name) = content["name"]
    else { return Block(content: content) }
    if let problem {
      return Block(content: content, call: .invalidToolCall(id: id, name: name, reason: problem))
    }
    let call = ToolCall(id: id, name: name, input: content["input"] ?? .object([:]))
    return Block(content: content, call: .toolCall(call))
  }
}

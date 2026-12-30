import CerebryteProtocol
import Foundation

/// What a provider's reply reported it used (docs/spec/gateway.md, "Settlement"), read from an `anthropic-messages`
/// stream as its bytes arrive and never held whole: each event up to ``eventMaximum`` bytes, and of those only
/// `message_start`, `message_delta` and `error` read. `message_start` names the model and its first counts;
/// each `message_delta` gives the running totals, and the last may list every attempt the provider made, the declined
/// ones too, in `usage.iterations`. An event past the most, one of these that is not of its form, and an `error` event
/// make the usage unknown, as does a stream with no `message_start`.
struct ProviderUsage: Sendable {
  /// The most bytes of one event held while it arrives.
  static let eventMaximum = 64 << 10

  /// The bytes of the line arriving, with no line feed yet.
  private var line = Data()
  /// The current event's name and data, until the blank line that ends it.
  private var name: String?
  private var data = Data()
  /// The model `message_start` named.
  private var model: String?
  /// The latest counts, each the last one given.
  private var tokens: TokenCounts?
  /// The attempts the last `usage.iterations` listed.
  private var attempts: [Attempt]?
  private var isUnknown = false

  /// One attempt the provider made: the model that ran it, and what it used.
  struct Attempt: Equatable, Sendable {
    let model: String
    let tokens: TokenCounts
  }

  /// Reads `chunk`, as the reply's bytes go on from where the last left off.
  mutating func scan(_ chunk: Data) {
    var rest = chunk[...]
    while !isUnknown, let feed = rest.firstIndex(of: 0x0A) {
      line.append(rest[..<feed])
      rest = rest[rest.index(after: feed)...]
      take(line.last == 0x0D ? line.dropLast() : line)
      line.removeAll(keepingCapacity: true)
    }
    guard !isUnknown else { return }
    line.append(rest)
    if line.count + data.count > Self.eventMaximum { unknown() }
  }

  /// What the stream reported, priced by `route`: the route's prices for its model, `fallback_prices` for another.
  /// Every attempt `usage.iterations` lists is priced by its own model; with none listed, the counts are
  /// `message_start`'s model's.
  func charge(on route: ModelRoute) -> UsageCharge {
    guard !isUnknown, let tokens,
      let attempts = attempts ?? model.map({ [Attempt(model: $0, tokens: tokens)] }),
      let answering = attempts.last
    else { return .unknown }
    let used = ReportedUsage(
      model: answering.model, tokens: attempts.dropFirst().reduce(attempts[0].tokens) { $0 + $1.tokens })
    var cost: UInt64 = 0
    for attempt in attempts {
      let prices = attempt.model == route.model ? route.prices : route.fallbackPrices[attempt.model]
      guard let prices else { return .unpriced(model: attempt.model, usage: used) }
      cost = cost.saturatingAdd(attempt.tokens.cost(at: prices))
    }
    return .priced(amount: cost / 1_000_000 + (cost % 1_000_000 == 0 ? 0 : 1), usage: used)
  }

  /// One line of the stream, its line feed and any carriage return before it taken off.
  private mutating func take(_ line: Data) {
    guard !line.isEmpty else {
      dispatch()
      return
    }
    if let value = Self.value(of: Self.eventField, in: line) {
      name = String(decoding: value, as: UTF8.self)
    } else if let value = Self.value(of: Self.dataField, in: line) {
      if !data.isEmpty { data.append(0x0A) }
      data.append(value)
    }
  }

  private static let eventField = Data("event:".utf8)
  private static let dataField = Data("data:".utf8)

  /// The value of the field `prefix` names, with its colon, on `line`, one space after the colon taken off; nil for
  /// another field or a comment.
  private static func value(of prefix: Data, in line: Data) -> Data? {
    guard line.starts(with: prefix) else { return nil }
    let value = line.dropFirst(prefix.count)
    return value.first == 0x20 ? value.dropFirst() : value
  }

  /// Reads the event that a blank line ended, and starts the next.
  private mutating func dispatch() {
    defer { (name, data) = (nil, Data()) }
    switch name {
    case "message_start":
      guard let event = Self.decode(StartEvent.self, data, type: "message_start") else { return unknown() }
      model = event.message.model
      tokens = event.message.usage.map { $0.counts(over: TokenCounts()) } ?? tokens
    case "message_delta":
      guard let event = Self.decode(DeltaEvent.self, data, type: "message_delta") else { return unknown() }
      guard let usage = event.usage else { return }
      tokens = usage.counts(over: tokens ?? TokenCounts())
      if let iterations = usage.iterations, !iterations.isEmpty {
        attempts = iterations.map { Attempt(model: $0.model, tokens: $0.counts(over: TokenCounts())) }
      }
    case "error": unknown()
    default: return
    }
  }

  private mutating func unknown() {
    isUnknown = true
    (line, data) = (Data(), Data())
  }

  /// `data` decoded as `Event`, of the type `type`, with every count it holds from 0 to 2^53 − 1, as the provider's
  /// JSON numbers are exact; nil otherwise.
  private static func decode<Event: Decodable & Typed>(_: Event.Type, _ data: Data, type: String) -> Event? {
    guard let event = try? JSONDecoder().decode(Event.self, from: data), event.type == type,
      event.counts.allSatisfy({ (0...RosterVerifier.maximumInteger).contains($0) })
    else { return nil }
    return event
  }

  private protocol Typed {
    var type: String { get }
    var counts: [Int64] { get }
  }

  private struct StartEvent: Decodable, Typed {
    let type: String
    let message: Message
    var counts: [Int64] { message.usage?.counts ?? [] }

    struct Message: Decodable {
      let model: String?
      let usage: Usage?
    }
  }

  private struct DeltaEvent: Decodable, Typed {
    let type: String
    let usage: Usage?
    var counts: [Int64] { usage?.counts ?? [] }
  }

  /// A `usage` object: each count the provider gives, null or absent when it gives none.
  private struct Usage: Decodable {
    let input_tokens: Int64?
    let output_tokens: Int64?
    let cache_creation_input_tokens: Int64?
    let cache_read_input_tokens: Int64?
    let iterations: [Iteration]?

    var counts: [Int64] {
      [input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens].compactMap { $0 }
        + (iterations ?? []).flatMap(\.counts)
    }

    /// `previous`, with each count this one gives in its place.
    func counts(over previous: TokenCounts) -> TokenCounts {
      TokenCounts(
        input: input_tokens ?? previous.input, output: output_tokens ?? previous.output,
        cacheWrite: cache_creation_input_tokens ?? previous.cacheWrite,
        cacheRead: cache_read_input_tokens ?? previous.cacheRead)
    }
  }

  /// An attempt of `usage.iterations`.
  private struct Iteration: Decodable {
    let model: String
    let input_tokens: Int64?
    let output_tokens: Int64?
    let cache_creation_input_tokens: Int64?
    let cache_read_input_tokens: Int64?

    var counts: [Int64] {
      [input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens].compactMap { $0 }
    }

    func counts(over previous: TokenCounts) -> TokenCounts {
      TokenCounts(
        input: input_tokens ?? previous.input, output: output_tokens ?? previous.output,
        cacheWrite: cache_creation_input_tokens ?? previous.cacheWrite,
        cacheRead: cache_read_input_tokens ?? previous.cacheRead)
    }
  }
}

/// Tokens of one attempt, or of every attempt together, each from 0 to 2^53 − 1 as reported.
struct TokenCounts: Equatable, Sendable {
  var input: Int64 = 0
  var output: Int64 = 0
  var cacheWrite: Int64 = 0
  var cacheRead: Int64 = 0

  /// Each count added, held at the most an `Int64` holds rather than wrapping.
  static func + (left: Self, right: Self) -> Self {
    func sum(_ one: Int64, _ other: Int64) -> Int64 {
      let (sum, overflow) = one.addingReportingOverflow(other)
      return overflow ? .max : sum
    }
    return Self(
      input: sum(left.input, right.input), output: sum(left.output, right.output),
      cacheWrite: sum(left.cacheWrite, right.cacheWrite), cacheRead: sum(left.cacheRead, right.cacheRead))
  }

  /// What these tokens cost at `prices`, in millionths of a USD per million tokens, so a millionth of that is the
  /// cost in millionths of a USD; held at the most a `UInt64` holds rather than wrapping.
  func cost(at prices: ModelPrices) -> UInt64 {
    [
      (input, prices.input), (output, prices.output), (cacheWrite, prices.cacheWrite),
      (cacheRead, prices.cacheRead),
    ]
    .reduce(0) { total, pair in
      let (product, overflow) = UInt64(pair.0).multipliedReportingOverflow(by: UInt64(pair.1))
      return total.saturatingAdd(overflow ? .max : product)
    }
  }
}

/// What a provider's reply reported: the model that answered, and the tokens of every attempt together.
struct ReportedUsage: Equatable, Sendable {
  let model: String
  let tokens: TokenCounts
}

/// What a reply that came to its end costs by the usage it reported.
enum UsageCharge: Equatable, Sendable {
  /// In millionths of a USD, rounded up, before it is held to the reservation.
  case priced(amount: UInt64, usage: ReportedUsage)
  /// An attempt ran on `model`, which the route gives no price.
  case unpriced(model: String, usage: ReportedUsage)
  /// Malformed, cut, an `error` event, or no usage at all.
  case unknown
}

extension UInt64 {
  fileprivate func saturatingAdd(_ other: UInt64) -> UInt64 {
    let (sum, overflow) = addingReportingOverflow(other)
    return overflow ? .max : sum
  }
}

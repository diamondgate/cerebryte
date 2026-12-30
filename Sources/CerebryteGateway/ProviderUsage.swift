import CerebryteProtocol
import Foundation

/// What a provider's reply reported it used (docs/spec/gateway.md, "Settlement"), read from an `anthropic-messages`
/// stream as its bytes arrive and never held whole: each event up to ``eventMaximum`` bytes, its lines ended by a line
/// feed, a carriage return or both, as server-sent events end them, and of its events only `message_start`,
/// `message_delta`, `message_stop` and `error` read. `message_start` names the model and its first counts; each
/// `message_delta` gives the running totals, and may list every attempt the provider made, the declined ones too, in
/// `usage.iterations`. The usage is known only once `message_stop` came, and the stream ended with no event partway:
/// an event past the most, one of these that is not of its form, an `error` event, a stream with no `message_start`,
/// and one that ends before `message_stop` or partway through an event, leave it unknown.
struct ProviderUsage: Sendable {
  /// The most bytes of one event held while it arrives: its name, its data, and the line arriving.
  static let eventMaximum = 64 << 10

  /// The most attempts one `usage.iterations` may list: far more than a provider makes for one request, so a list past
  /// it is not of the form a reply takes, and the usage is unknown.
  static let attemptsMaximum = 64

  /// The bytes of the line arriving, with no line ending yet.
  private var line = Data()
  /// Whether the last chunk ended with a carriage return, so a line feed that starts the next ends no other line.
  private var afterCarriageReturn = false
  /// The current event's name and data, until the blank line that ends it.
  private var name: String?
  private var data = Data()
  /// The model `message_start` named.
  private var model: String?
  /// The latest counts, each the last one given.
  private var tokens: TokenCounts?
  /// The attempts the latest `message_delta` with a usage listed; nil when it listed none.
  private var attempts: [Attempt]?
  /// Whether `message_stop` came.
  private var stopped = false
  private var isUnknown = false

  /// One attempt the provider made: the model that ran it, and what it used.
  struct Attempt: Equatable, Sendable {
    let model: String
    let tokens: TokenCounts
  }

  /// Reads `chunk`, as the reply's bytes go on from where the last left off; an empty one changes nothing, so a
  /// carriage return and the line feed after it end one line however they are split. A line that would take the
  /// event past ``eventMaximum`` makes the usage unknown before any of it is held, however the bytes are split.
  mutating func scan(_ chunk: Data) {
    guard !chunk.isEmpty else { return }
    var rest = chunk[...]
    if afterCarriageReturn, rest.first == 0x0A { rest = rest.dropFirst() }
    afterCarriageReturn = false
    while !isUnknown, let end = rest.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
      guard fits(end - rest.startIndex) else { return unknown() }
      line.append(rest[..<end])
      let carriageReturn = rest[end] == 0x0D
      rest = rest[rest.index(after: end)...]
      if carriageReturn {
        if rest.first == 0x0A { rest = rest.dropFirst() } else if rest.isEmpty { afterCarriageReturn = true }
      }
      take(line)
      line.removeAll(keepingCapacity: true)
    }
    guard !isUnknown else { return }
    guard fits(rest.count) else { return unknown() }
    line.append(rest)
  }

  /// Whether `count` more bytes of the line arriving keep the event within ``eventMaximum``.
  private func fits(_ count: Int) -> Bool {
    line.count + count + data.count + (name?.utf8.count ?? 0) <= Self.eventMaximum
  }

  /// What the stream reported, priced by `route`: the route's prices for its model, `fallback_prices` for another.
  /// Every attempt `usage.iterations` lists is priced by its own model; with none listed, the counts are
  /// `message_start`'s model's. Unknown until `message_stop` came, and when anything of an event is held after it.
  func charge(on route: ModelRoute) -> UsageCharge {
    guard !isUnknown, stopped, name == nil, data.isEmpty, line.isEmpty, let tokens,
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

  /// One line of the stream, its line ending taken off.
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

  private static let eventField = Data("event".utf8)
  private static let dataField = Data("data".utf8)

  /// The value of the field `name` on `line`: what follows its colon, one space after the colon taken off, or nothing
  /// for a line of the name alone; nil for another field or a comment.
  private static func value(of name: Data, in line: Data) -> Data? {
    guard line.starts(with: name) else { return nil }
    let rest = line.dropFirst(name.count)
    guard let colon = rest.first else { return rest }
    guard colon == 0x3A else { return nil }
    let value = rest.dropFirst()
    return value.first == 0x20 ? value.dropFirst() : value
  }

  /// Reads the event that a blank line ended, and starts the next; a blank line with nothing before it ends no event.
  /// After `message_stop` only an `error` is read, which makes the usage unknown.
  private mutating func dispatch() {
    defer { (name, data) = (nil, Data()) }
    guard name != nil || !data.isEmpty else { return }
    guard !stopped || name == "error" else { return }
    switch name {
    case "message_start":
      guard let event = Self.decode(StartEvent.self, data, type: "message_start") else { return unknown() }
      model = event.message.model
      tokens = event.message.usage.map { $0.counts(over: TokenCounts()) } ?? tokens
    case "message_delta":
      guard let event = Self.decode(DeltaEvent.self, data, type: "message_delta") else { return unknown() }
      guard let usage = event.usage else { return }
      tokens = usage.counts(over: tokens ?? TokenCounts())
      attempts = usage.iterations.flatMap { iterations in
        iterations.isEmpty ? nil : iterations.map { Attempt(model: $0.model, tokens: $0.tokens) }
      }
    case "message_stop": stopped = true
    case "error": unknown()
    default: return
    }
  }

  private mutating func unknown() {
    isUnknown = true
    (line, data) = (Data(), Data())
  }

  /// `data` decoded as `Event`, of the type `type`, with every count it holds from 0 to 2^53 − 1, as the provider's
  /// JSON numbers are exact, and at most ``attemptsMaximum`` attempts; nil otherwise.
  private static func decode<Event: Decodable & Typed>(_: Event.Type, _ data: Data, type: String) -> Event? {
    guard let event = try? JSONDecoder().decode(Event.self, from: data), event.type == type,
      event.attempts <= attemptsMaximum,
      event.counts.allSatisfy({ (0...RosterVerifier.maximumInteger).contains($0) })
    else { return nil }
    return event
  }

  private protocol Typed {
    var type: String { get }
    var counts: [Int64] { get }
    var attempts: Int { get }
  }

  private struct StartEvent: Decodable, Typed {
    let type: String
    let message: Message
    var counts: [Int64] { message.usage?.counts ?? [] }
    var attempts: Int { message.usage?.iterations?.count ?? 0 }

    struct Message: Decodable {
      let model: String?
      let usage: Usage?
    }
  }

  private struct DeltaEvent: Decodable, Typed {
    let type: String
    let usage: Usage?
    var counts: [Int64] { usage?.counts ?? [] }
    var attempts: Int { usage?.iterations?.count ?? 0 }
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

  /// An attempt of `usage.iterations`, which gives all four of its counts: one that leaves one out, or gives it null,
  /// is not of its form.
  private struct Iteration: Decodable {
    let model: String
    let input_tokens: Int64
    let output_tokens: Int64
    let cache_creation_input_tokens: Int64
    let cache_read_input_tokens: Int64

    var counts: [Int64] {
      [input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens]
    }

    var tokens: TokenCounts {
      TokenCounts(
        input: input_tokens, output: output_tokens, cacheWrite: cache_creation_input_tokens,
        cacheRead: cache_read_input_tokens)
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

import CerebryteProtocol
import Foundation
import Testing

@testable import CerebryteGateway

// Reading the usage a provider's stream reports, and pricing it by the charge table (docs/spec/gateway.md,
// "Settlement").

/// The scene's prices: 3 USD a million input tokens, 15 output, 3.75 to write the cache, 0.30 to read it.
private let large = ModelPrices(
  input: 3_000_000, output: 15_000_000, cacheWrite: 3_750_000, cacheRead: 300_000)
/// A third of them.
private let small = ModelPrices(
  input: 1_000_000, output: 5_000_000, cacheWrite: 1_250_000, cacheRead: 100_000)

/// A route to `model-large` that may fall back to `model-small`.
private let route = ModelRoute(
  name: "claude-opus", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000, prices: large,
  versions: ["2023-06-01"], betas: [], fallbacks: true, fallbackPrices: ["model-small": small])

/// One server-sent event of `name` with `data`, as the provider frames it.
func event(_ name: String, _ data: String) -> String {
  "event: \(name)\ndata: \(data)\n\n"
}

/// A `message_start` naming `model`, with its first counts.
func messageStart(model: String = "model-large", input: Int64 = 1_000, cacheWrite: Int64 = 0) -> String {
  event(
    "message_start",
    #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"\#(model)","#
      + #""content":[],"usage":{"input_tokens":\#(input),"output_tokens":1,"#
      + #""cache_creation_input_tokens":\#(cacheWrite),"cache_read_input_tokens":0}}}"#)
}

/// A `message_delta` with `usage`, the running totals.
func messageDelta(_ usage: String = #"{"output_tokens":500}"#) -> String {
  event("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":\#(usage)}"#)
}

/// One attempt of `usage.iterations`, of `type` on `model`, with all four of its counts.
func iteration(
  _ type: String = "message", model: String = "model-large", input: Int64 = 0, output: Int64 = 0,
  cacheWrite: Int64 = 0, cacheRead: Int64 = 0
) -> String {
  #"{"type":"\#(type)","model":"\#(model)","input_tokens":\#(input),"output_tokens":\#(output),"#
    + #""cache_creation_input_tokens":\#(cacheWrite),"cache_read_input_tokens":\#(cacheRead)}"#
}

/// A usage listing `attempts` in `usage.iterations`, its totals' output `output`.
func iterations(_ attempts: [String], output: Int64 = 0) -> String {
  #"{"output_tokens":\#(output),"iterations":[\#(attempts.joined(separator: ","))]}"#
}

/// The `message_stop` that ends a stream.
let messageStop = event("message_stop", #"{"type":"message_stop"}"#)

/// A whole stream: its start, a text delta, the delta with `usage`, and its stop.
func stream(start: String = messageStart(), usage: String = #"{"output_tokens":500}"#) -> String {
  start
    + event(
      "content_block_delta",
      #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"usage: not this one"}}"#)
    + messageDelta(usage) + messageStop
}

/// What `text` reports, scanned in chunks of `size` bytes, priced on `route`.
private func charge(_ text: String, chunkedBy size: Int? = nil) -> UsageCharge {
  let bytes = Data(text.utf8)
  var usage = ProviderUsage()
  let step = size ?? max(bytes.count, 1)
  for start in stride(from: 0, to: bytes.count, by: step) {
    usage.scan(bytes[start..<min(start + step, bytes.count)])
  }
  return usage.charge(on: route)
}

@Suite(.timeLimit(.minutes(1))) struct ProviderUsageTests {
  /// The last counts stand: `message_start`'s input, the delta's output, priced and rounded up to a millionth of a
  /// USD.
  @Test(.timeLimit(.minutes(1))) func theLastCountsArePricedAndRoundedUp() {
    #expect(
      charge(stream())
        == .priced(
          amount: 10_500,
          usage: ReportedUsage(model: "model-large", tokens: TokenCounts(input: 1_000, output: 500))))
    #expect(
      charge(stream(start: messageStart(input: 1), usage: #"{"output_tokens":0}"#))
        == .priced(amount: 3, usage: ReportedUsage(model: "model-large", tokens: TokenCounts(input: 1))))
    let tenthsOfAMillionth = #"{"output_tokens":0,"cache_read_input_tokens":1}"#
    #expect(
      charge(stream(start: messageStart(input: 0), usage: tenthsOfAMillionth))
        == .priced(amount: 1, usage: ReportedUsage(model: "model-large", tokens: TokenCounts(cacheRead: 1))))
    #expect(
      charge(stream(start: messageStart(input: 0), usage: #"{"output_tokens":0}"#))
        == .priced(amount: 0, usage: ReportedUsage(model: "model-large", tokens: TokenCounts())))
  }

  /// Every cache count is priced at its own price.
  @Test(.timeLimit(.minutes(1))) func theCacheIsPricedByItsOwnPrices() {
    let usage =
      #"{"input_tokens":10,"output_tokens":20,"cache_creation_input_tokens":1000,"#
      + #""cache_read_input_tokens":2000}"#
    let tokens = TokenCounts(input: 10, output: 20, cacheWrite: 1_000, cacheRead: 2_000)
    let amount: UInt64 = 30 + 300 + 3_750 + 600
    #expect(
      charge(stream(usage: usage))
        == .priced(amount: amount, usage: ReportedUsage(model: "model-large", tokens: tokens)))
  }

  /// Split anywhere, at every byte, its lines ended by a line feed, a carriage return or both, and with empty chunks
  /// between a carriage return and its line feed, the stream reports the same.
  @Test(.timeLimit(.minutes(1))) func aStreamSplitAnywhereReportsTheSame() {
    let whole = charge(stream())
    #expect(whole != .unknown)
    for size in 1...40 { #expect(charge(stream(), chunkedBy: size) == whole, "\(size)") }
    for ending in ["\r\n", "\r"] {
      let ended = stream().replacingOccurrences(of: "\n", with: ending)
      for size in [1, 2, 3, 7, ended.utf8.count] {
        #expect(charge(ended, chunkedBy: size) == whole, "\(ending.utf8.count) \(size)")
      }
    }
    var interrupted = ProviderUsage()
    for byte in Data(stream().replacingOccurrences(of: "\n", with: "\r\n").utf8) {
      interrupted.scan(Data([byte]))
      interrupted.scan(Data())
    }
    #expect(interrupted.charge(on: route) == whole)
  }

  /// The usage is known only once `message_stop` came and the stream ended with no event partway: a reply cut after
  /// its first counts, one whose last `message_delta` or `message_stop` has no blank line after it, and one with part
  /// of a line after its stop, leave it unknown. After its stop, events are passed over, but an `error` is not.
  @Test(.timeLimit(.minutes(1))) func theUsageIsKnownOnlyOnceTheStreamStopped() {
    let text = event(
      "content_block_delta",
      #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"x"}}"#)
    let delta = messageDelta()
    let unknown = [
      messageStart() + text,
      messageStart() + text + String(delta.dropLast()),
      messageStart() + text + delta,
      messageStart() + text + delta + String(messageStop.dropLast()),
      stream() + "event: ping",
      stream() + "event: ping\n",
      stream() + "data: {}\n",
      stream() + event("error", #"{"type":"error"}"#),
    ]
    for (index, cut) in unknown.enumerated() {
      for size in [1, 5, cut.utf8.count] {
        #expect(charge(cut, chunkedBy: size) == .unknown, "\(index) \(size)")
      }
    }
    for known in [
      stream() + "\n\n", stream() + event("ping", #"{"type":"ping"}"#),
      stream() + messageDelta(#"{"output_tokens":9}"#),
    ] {
      #expect(charge(known) == charge(stream()))
    }
  }

  /// The bound of one event holds however the stream is split: an event of valid JSON whose name and data line reach
  /// ``ProviderUsage/eventMaximum`` is read, and one a byte past it leaves the usage unknown, in one chunk or many;
  /// the bound is of the event's name and data lines together, each of which may fit.
  @Test(.timeLimit(.minutes(1))) func anEventPastItsBoundIsUnknownHoweverItIsSplit() {
    func padded(to length: Int) -> String {
      let json = #"{"type":"message_delta","usage":{"output_tokens":500}}"#
      let line =
        "data: " + json.dropLast() + String(repeating: " ", count: length - 6 - json.utf8.count) + "}"
      #expect(line.utf8.count == length)
      return messageStart() + "event: message_delta\n" + line + "\n\n" + messageStop
    }
    let whole = charge(stream())
    let name = "message_delta".utf8.count
    let atMost = padded(to: ProviderUsage.eventMaximum - name)
    let past = padded(to: ProviderUsage.eventMaximum - name + 1)
    let large = padded(to: 192 << 10)
    func split(padding: Int) -> String {
      let spaces = String(repeating: " ", count: padding)
      return messageStart() + "event: message_delta\ndata: {\"type\":\"message_delta\"," + spaces
        + "\ndata: \"usage\":{\"output_tokens\":500}" + spaces + "}\n\n" + messageStop
    }
    func named(_ length: Int, data padding: Int) -> String {
      messageStart() + "event: " + String(repeating: "n", count: length) + "\ndata: "
        + String(repeating: " ", count: padding) + "{}\n\n" + messageStop
    }
    let nameWithin = named(30_000, data: 30_000)
    let namePast = named(40_000, data: 30_000)
    let linesWithin = split(padding: 32_000)
    let linesPast = split(padding: 33_000)
    for size in [1, 7, 4_096, 65_536, 1 << 20] {
      #expect(charge(nameWithin, chunkedBy: size) == charge(messageStart() + messageStop), "\(size)")
      #expect(charge(namePast, chunkedBy: size) == .unknown, "\(size)")
      #expect(charge(linesWithin, chunkedBy: size) == whole, "\(size)")
      #expect(charge(linesPast, chunkedBy: size) == .unknown, "\(size)")
      #expect(charge(atMost, chunkedBy: size) == whole, "\(size)")
      #expect(charge(past, chunkedBy: size) == .unknown, "\(size)")
      #expect(charge(large, chunkedBy: size) == .unknown, "\(size)")
    }
  }

  /// A later `message_delta` with a usage and no attempts gives the totals that stand, priced on `message_start`'s
  /// model; one with no usage changes nothing.
  @Test(.timeLimit(.minutes(1))) func theLatestUsageStands() {
    let listed = iterations([iteration(input: 1_000, output: 10)], output: 10)
    let text =
      messageStart() + messageDelta(listed) + messageDelta(#"{"output_tokens":700}"#)
      + event("message_delta", #"{"type":"message_delta","delta":{}}"#) + messageStop
    #expect(
      charge(text)
        == .priced(
          amount: 13_500,
          usage: ReportedUsage(model: "model-large", tokens: TokenCounts(input: 1_000, output: 700))))
    #expect(
      charge(messageStart() + messageDelta(#"{"output_tokens":700}"#) + messageDelta(listed) + messageStop)
        == .priced(
          amount: 3_150,
          usage: ReportedUsage(model: "model-large", tokens: TokenCounts(input: 1_000, output: 10))))
  }

  /// An attempt that leaves out any of its four counts, or gives one null, and a list of more than
  /// ``ProviderUsage/attemptsMaximum`` attempts, leave the usage unknown; a list of exactly that many is read.
  @Test(.timeLimit(.minutes(1))) func anAttemptMustGiveEveryCountAndTheirNumberIsBounded() {
    let whole = iteration(input: 1, output: 2, cacheWrite: 3, cacheRead: 4)
    let counts = [
      ("input_tokens", 1), ("output_tokens", 2), ("cache_creation_input_tokens", 3),
      ("cache_read_input_tokens", 4),
    ]
    for (count, value) in counts {
      let given = #","\#(count)":\#(value)"#
      #expect(whole.contains(given), "\(count)")
      let left = whole.replacingOccurrences(of: given, with: "")
      #expect(charge(stream(usage: iterations([left]))) == .unknown, "\(count)")
      let null = whole.replacingOccurrences(of: given, with: #","\#(count)":null"#)
      #expect(charge(stream(usage: iterations([null]))) == .unknown, "\(count)")
    }
    #expect(charge(stream(usage: iterations([whole]))) != .unknown)
    let most = ProviderUsage.attemptsMaximum
    #expect(
      charge(stream(usage: iterations(Array(repeating: iteration(output: 1), count: most)))) != .unknown)
    #expect(
      charge(stream(usage: iterations(Array(repeating: iteration(output: 1), count: most + 1)))) == .unknown)
  }

  /// With fallbacks, every attempt `usage.iterations` lists is priced by its own model, the declined one too, and
  /// the model reported is the one that answered.
  @Test(.timeLimit(.minutes(1))) func everyAttemptIsPricedByItsOwnModel() {
    let usage = iterations(
      [
        iteration(input: 1_000, output: 10),
        iteration("fallback_message", model: "model-small", input: 1_000, output: 400),
      ], output: 410)
    #expect(
      charge(stream(start: messageStart(model: "model-small"), usage: usage))
        == .priced(
          amount: 6_150,
          usage: ReportedUsage(model: "model-small", tokens: TokenCounts(input: 2_000, output: 410))))
  }

  /// An attempt on a model the route gives no price is unpriced, by that model, whatever else was priced.
  @Test(.timeLimit(.minutes(1))) func anAttemptOnAModelWithNoPriceIsUnpriced() {
    let usage = iterations([
      iteration(input: 1, output: 1),
      iteration("fallback_message", model: "model-other", input: 1, output: 1),
    ])
    #expect(
      charge(stream(usage: usage))
        == .unpriced(
          model: "model-other",
          usage: ReportedUsage(model: "model-other", tokens: TokenCounts(input: 2, output: 2))))
    #expect(
      charge(stream(start: messageStart(model: "model-unknown")))
        == .unpriced(
          model: "model-unknown",
          usage: ReportedUsage(model: "model-unknown", tokens: TokenCounts(input: 1_000, output: 500))))
  }

  /// An `error` event, an event past the most, one of the events read that is not of its form, a count out of
  /// range, or a stream with no `message_start`, leaves the usage unknown.
  @Test(.timeLimit(.minutes(1))) func aStreamNotOfItsFormLeavesTheUsageUnknown() {
    let unknown: [String] = [
      stream() + event("error", #"{"type":"error","error":{"type":"overloaded_error","message":"x"}}"#),
      messageStart() + event("error", #"{"type":"error"}"#) + messageDelta(),
      messageDelta() + event("message_stop", "{}"),
      "",
      stream(start: event("message_start", "{not json")),
      stream(start: event("message_start", #"{"type":"message_delta","message":{}}"#)),
      stream(usage: #"{"output_tokens":-1}"#),
      stream(usage: #"{"output_tokens":9007199254740992}"#),
      stream(usage: #"{"output_tokens":"500"}"#),
      stream(usage: #"{"output_tokens":1.5}"#),
      messageStart() + "event: message_delta\ndata: "
        + String(repeating: " ", count: ProviderUsage.eventMaximum)
        + "\n\n",
      messageStart() + "event: ping\ndata: " + String(repeating: "x", count: ProviderUsage.eventMaximum + 1),
    ]
    for (index, text) in unknown.enumerated() {
      #expect(charge(text) == .unknown, "\(index)")
      #expect(charge(text, chunkedBy: 7) == .unknown, "\(index)")
    }
    #expect(charge(stream(usage: #"{"output_tokens":9007199254740991}"#)) != .unknown)
  }

  /// An event's `data` lines are joined with line feeds, as server-sent events join them: split where JSON takes
  /// whitespace, it reads the same, and split inside a number, the line feed between makes it no longer JSON. A field
  /// named alone has an empty value: a bare `data` adds an empty line, and a bare `event` names the event nothing.
  @Test(.timeLimit(.minutes(1))) func anEventsDataLinesAreJoinedWithLineFeeds() {
    let split =
      messageStart()
      + "event: message_delta\ndata: {\"type\":\"message_delta\",\ndata: \"usage\":{\"output_tokens\":500}}\n\n"
      + messageStop
    #expect(charge(split) == charge(stream()))
    let bare =
      messageStart()
      + "event: message_delta\ndata: {\"type\":\"message_delta\",\ndata\ndata:\"usage\":{\"output_tokens\":500}}\n\n"
      + messageStop
    #expect(charge(bare) == charge(stream()))
    let unnamed =
      messageStart()
      + "event: message_delta\nevent\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":500}}\n\n"
      + messageStop
    #expect(charge(unnamed) == charge(messageStart() + messageStop))
    #expect(charge(unnamed) != charge(stream()))
    let inNumber =
      messageStart()
      + "event: message_delta\ndata: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":5\ndata: 00}}\n\n"
      + messageStop
    #expect(charge(inNumber) == .unknown)
    #expect(charge(inNumber.replacingOccurrences(of: "5\ndata: 00", with: "500")) == charge(stream()))
  }

  /// Events other than those read, and fields other than `event` and `data`, those whose names begin with theirs too,
  /// are passed over.
  @Test(.timeLimit(.minutes(1))) func otherEventsAndFieldsArePassedOver() {
    let noisy =
      ": a comment\nid: 7\nretry: 10\ndatabase: 1\neventual: 2\n" + event("ping", #"{"type":"ping"}"#)
      + stream()
      + event("unknown_later_event", "not json at all")
    #expect(charge(noisy) == charge(stream()))
  }

  /// Counts that cannot be summed or priced in range are held at the most, never wrapped: past any reservation, which
  /// the journal holds the charge to.
  @Test(.timeLimit(.minutes(1))) func aCostPastTheRangeIsHeldAtTheMost() {
    let most = RosterVerifier.maximumInteger
    let usage = iterations(Array(repeating: iteration(output: most), count: 3))
    guard case .priced(let amount, _) = charge(stream(usage: usage)) else {
      Issue.record("not priced")
      return
    }
    #expect(amount == UInt64.max / 1_000_000 + 1)
    #expect(amount > ModelRequests.reservation(forBodyOf: 4 << 20, on: route))
    #expect(TokenCounts(input: .max) + TokenCounts(input: 1) == TokenCounts(input: .max))
    #expect(TokenCounts(output: .max).cost(at: large) == .max)
  }
}

@Suite(.timeLimit(.minutes(1))) struct UsagePeriodTests {
  /// Days and months are UTC, and each ends exactly at the next one's first second, a leap day and a year's end too.
  @Test(.timeLimit(.minutes(1))) func daysAndMonthsAreUTC() {
    let lastSecond = UsagePeriod(at: 1_798_761_599)  // 2026-12-31T23:59:59Z
    #expect(lastSecond.day == "2026-12-31")
    #expect(lastSecond.month == "2026-12")
    #expect(lastSecond.dayEnds == 1_798_761_600)
    #expect(lastSecond.monthEnds == 1_798_761_600)
    let next = UsagePeriod(at: 1_798_761_600)  // 2027-01-01T00:00:00Z
    #expect(next.day == "2027-01-01")
    #expect(next.month == "2027-01")
    #expect(next.dayEnds == 1_798_848_000)
    #expect(next.monthEnds == 1_801_440_000)  // 2027-02-01
    let leap = UsagePeriod(at: 1_835_395_200)  // 2028-02-29T00:00:00Z
    #expect(leap.day == "2028-02-29")
    #expect(leap.dayEnds == 1_835_481_600)
    #expect(leap.monthEnds == 1_835_481_600)  // 2028-03-01
    #expect(Budget.deviceDay.resets(next) == next.dayEnds)
    #expect(Budget.deviceMonth.resets(next) == next.monthEnds)
    #expect(Budget.fleetMonth.resets(next) == next.monthEnds)
  }

  /// The month a count of months before, across a year's end.
  @Test(.timeLimit(.minutes(1))) func aMonthBeforeCountsBackAcrossYears() {
    let january = UsagePeriod(at: 1_798_761_600)
    #expect(january.month(before: 0) == "2027-01")
    #expect(january.month(before: 1) == "2026-12")
    #expect(january.month(before: 12) == "2026-01")
    #expect(january.month(before: 13) == "2025-12")
    #expect(UsagePeriod(at: 1_835_395_200).month(before: 119) == "2018-03")
  }
}

@Suite(.timeLimit(.minutes(1))) struct SettlementTests {
  private let usage = ReportedUsage(model: "model-large", tokens: TokenCounts(input: 1, output: 2))

  /// A reply that came to its end with a 2xx status is charged its usage priced, or its reservation when the usage
  /// is unknown or unpriced; a reply whose head had an error status, whatever its end, a refused credential, and a
  /// request never handed to the transport are charged nothing; every other end of a request handed over is charged
  /// the reservation.
  @Test(.timeLimit(.minutes(1))) func theChargeTable() {
    let priced = UsageCharge.priced(amount: 7, usage: usage)
    func basis(
      _ end: ModelRequestEnd, status: Int? = 200, dispatched: Bool = true, charge: UsageCharge? = nil
    ) -> Settlement.Basis {
      Settlement(end: end, status: status, dispatched: dispatched, charge: charge).basis
    }
    #expect(Settlement(end: .completed, status: 200, dispatched: true, charge: priced).amount == 7)
    #expect(basis(.completed, charge: priced) == .usage)
    #expect(basis(.completed, status: 299, charge: priced) == .usage)
    #expect(basis(.completed, charge: .unknown) == .reservation)
    #expect(basis(.completed, charge: nil) == .reservation)
    let ends: [ModelRequestEnd] = [
      .completed, .canceled, .abandoned, .upstreamCut, .replyTooLarge, .grantEnded, .shutdown,
      .credentialRefused,
    ]
    for status in [199, 300, 400, 401, 429, 500, 529] {
      for end in ends {
        #expect(basis(end, status: status, charge: priced) == Settlement.Basis.none, "\(status) \(end)")
      }
    }
    #expect(basis(.credentialRefused, status: nil) == Settlement.Basis.none)
    for end: ModelRequestEnd in [
      .canceled, .abandoned, .upstreamUnreachable, .upstreamCut, .replyTooLarge, .grantEnded, .shutdown,
    ] {
      #expect(basis(end, charge: priced) == .reservation, "\(end)")
      #expect(basis(end, status: nil, charge: priced) == .reservation, "\(end)")
      #expect(basis(end, dispatched: false) == Settlement.Basis.none, "\(end)")
    }
    let unpriced = Settlement(
      end: .completed, status: 200, dispatched: true, charge: .unpriced(model: "model-other", usage: usage))
    #expect(unpriced.basis == .reservation)
    #expect(unpriced.unpriced == "model-other")
    #expect(unpriced.usage == usage)
    #expect(Settlement(end: .upstreamCut, status: 200, dispatched: true, charge: priced).usage == nil)
  }

  /// A reply's settlement is fixed with its first end, by whether the request was handed to the transport then: an
  /// end before charges nothing, and once it ended the request is not handed over. A later end, a usage read after,
  /// or letting go of the reply changes nothing.
  @Test(.timeLimit(.minutes(1))) func theSettlementIsFixedWithTheFirstEnd() {
    let priced = UsageCharge.priced(amount: 9, usage: usage)
    func log() -> ModelReplyLog { ModelReplyLog(maximumBytes: 1 << 10) }
    let early = log()
    early.end(.canceled)
    #expect(!early.dispatch())
    #expect(early.ending?.settlement.basis == Settlement.Basis.none)
    let canceled = log()
    #expect(canceled.dispatch())
    canceled.end(.canceled)
    canceled.complete(charging: priced)
    canceled.letGo()
    #expect(canceled.ending?.end == .canceled)
    #expect(canceled.ending?.settlement.basis == .reservation)
    let unsent = log()
    #expect(unsent.dispatch())
    unsent.endUnsent(.upstreamUnreachable)
    #expect(unsent.ending?.settlement.basis == Settlement.Basis.none)
    let cut = log()
    #expect(cut.dispatch())
    cut.end(.upstreamCut)
    cut.endUnsent(.upstreamUnreachable)
    #expect(cut.ending?.settlement.basis == .reservation)
    let completed = log()
    #expect(completed.dispatch())
    completed.record(UpstreamHead(status: 200, headers: [:]))
    #expect(completed.append(Data("event: x\n\n".utf8)))
    #expect(completed.ending == nil)
    completed.complete(charging: priced)
    completed.end(.canceled)
    #expect(completed.ending?.status == 200)
    completed.letGo()
    #expect(
      completed.ending?.settlement
        == Settlement(end: .completed, status: 200, dispatched: true, charge: priced))
    #expect(completed.ending?.length == 10)
    let large = log()
    #expect(large.dispatch())
    #expect(!large.append(Data(count: 2 << 10)))
    #expect(large.ending?.end == .replyTooLarge)
    #expect(large.ending?.settlement.basis == .reservation)
  }

  /// Each budget is its setting in millionths of a USD, and an unlimited one has no limit.
  @Test(.timeLimit(.minutes(1))) func theLimitsAreTheSettingsInMillionths() {
    var settings = GatewaySettings()
    #expect(BudgetLimits(settings).limit(of: .deviceDay) == 10_000_000)
    #expect(BudgetLimits(settings).limit(of: .deviceMonth) == 100_000_000)
    #expect(BudgetLimits(settings).limit(of: .fleetMonth) == 300_000_000)
    settings.modelBudgetDeviceMonthlyUSD = nil
    #expect(BudgetLimits(settings).limit(of: .deviceMonth) == nil)
  }
}

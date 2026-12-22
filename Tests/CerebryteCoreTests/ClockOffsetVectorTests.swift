import CerebryteCore
import Foundation
import Testing

// Clock offset vectors (spec/vectors/clock-offset.json, docs/spec/time.md, "Measurement"): the four times of a
// heartbeat exchange, in Unix milliseconds, and the bounds they give the node's clock less the coordinator's, or
// none for an exchange discarded; then runs of exchanges, the estimate each run leaves, and how often it started
// again; the standings readings leave against the limits ("Limits"); the offset and bound a device measures from
// its read of the authority, and whether it stops there ("Enrollment"); and the offset and bound a session
// handshake shows ("Sessions"). The expected values are written by hand in the generator below, not computed by the
// code under test. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func clockOffsetVectorsCheckAsSpecified() throws {
  #expect(try ClockOffsetVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1))) func clockOffsetVectorsAreTheGeneratorsOutput() throws {
  #expect(
    try ClockOffsetVectorFile.encoded(ClockOffsetVectorFile.generated())
      == Data(contentsOf: ClockOffsetVectorFile.url))
}

/// Exchanges taken and discarded, a round trip at the resolution's edge, which is never negative, and estimates over a full window, past
/// it, with ties, with nothing but discarded exchanges, and started again by one further from it than the
/// tolerance, or kept within it; read later than the last exchange, and after a gap longer than the window's span.
@Test(.timeLimit(.minutes(1))) func clockOffsetVectorsCoverEachRule() throws {
  let file = try ClockOffsetVectorFile.load()
  #expect(file.samples.contains { $0.sample?.roundTripMilliseconds == 0 && $0.exchange.roundTrip == -1 })
  #expect(file.samples.contains { $0.sample == nil && $0.exchange.roundTrip == -2 })
  #expect(file.samples.contains { $0.sample == nil && $0.exchange.roundTrip < -2 })
  #expect(file.samples.contains { $0.sample == nil && $0.exchange.roundTrip > 0 })
  #expect(file.estimates.contains { $0.exchanges.count > $0.window })
  #expect(file.estimates.contains { $0.estimate == nil && $0.discarded > 0 })
  #expect(file.estimates.contains { $0.estimate != nil && $0.discarded > 0 })
  #expect(file.estimates.contains { $0.restarted > 0 })
  #expect(file.estimates.contains { $0.restarted == 0 && $0.exchanges.count > 1 })
  #expect(file.estimates.contains { $0.floorMilliseconds != ClockOffsetTolerance.defaultFloorMilliseconds })
  #expect(file.estimates.contains { $0.estimateAtMilliseconds > ($0.atMilliseconds.last ?? 0) })
  #expect(
    file.estimates.contains { vectorCase in
      vectorCase.restarted > 0
        && (vectorCase.atMilliseconds.last ?? 0) > vectorCase.window * vectorCase.intervalMilliseconds
    })
}

/// Reads of the authority with the coordinator ahead and behind, of odd widths either way (an odd round trip), so a
/// midpoint at a half is taken away from zero, held by the coordinator, slow in coming, at each edge of the limit, and with no offset
/// that fits.
@Test(.timeLimit(.minutes(1))) func enrollmentClockOffsetVectorsCoverEachRule() throws {
  let enrollments = try ClockOffsetVectorFile.load().enrollments
  let measured = enrollments.compactMap { vectorCase in vectorCase.measure.map { (vectorCase, $0) } }
  #expect(measured.contains { $0.1.offsetMilliseconds > 0 && $0.0.exchange.roundTrip % 2 != 0 })
  #expect(measured.contains { $0.1.offsetMilliseconds < 0 && $0.0.exchange.roundTrip % 2 != 0 })
  #expect(measured.contains { $0.1.stops && $0.1.offsetMilliseconds > 0 })
  #expect(measured.contains { $0.1.stops && $0.1.offsetMilliseconds < 0 })
  #expect(
    measured.contains { !$0.1.stops && $0.1.offsetMilliseconds.magnitude > $0.0.limitMilliseconds.magnitude })
  #expect(measured.contains { $0.0.exchange.coordinatorRepliedAt > $0.0.exchange.coordinatorReceivedAt })
  #expect(enrollments.contains { $0.measure == nil })
}

/// Handshakes in step, with the responder ahead and behind, an accept slow in coming, and a midpoint at a half.
@Test(.timeLimit(.minutes(1))) func sessionClockOffsetVectorsCoverEachRule() throws {
  let sessions = try ClockOffsetVectorFile.load().sessions
  #expect(sessions.contains { $0.offsetSeconds > 0 } && sessions.contains { $0.offsetSeconds < 0 })
  #expect(sessions.contains { $0.boundSeconds > 1 && $0.elapsedMilliseconds >= 1_000 })
  #expect(sessions.contains { $0.helloAtMilliseconds % 1_000 != 0 })
}

/// Standings that trip, that recover by each path, that a broken run holds, and judged at each bound's edge, with
/// one-way readings and wide bounds, for a node that measures and one that does not.
@Test(.timeLimit(.minutes(1))) func clockStandingVectorsCoverEachRule() throws {
  let standings = try ClockOffsetVectorFile.load().standings
  for standing in ClockStanding.allCases {
    #expect(standings.contains { $0.standings.contains(standing.rawValue) })
  }
  #expect(standings.contains { $0.measuring } && standings.contains { !$0.measuring })
  #expect(standings.contains { $0.readings.contains { $0.highestMicroseconds == nil } })
  #expect(standings.contains { $0.samples != 3 } && standings.contains { $0.refuseMilliseconds != 5_000 })
  #expect(standings.contains { $0.standings.contains("refused") && $0.standings.last == "ok" })
  #expect(standings.contains { $0.standings.contains("refused") && $0.standings.last == "warning" })
}

/// A reset empties the window, and says whether it held anything.
@Test(.timeLimit(.minutes(1))) func aResetEmptiesTheWindow() throws {
  let base: Int64 = 1_800_000_000_000
  var estimator = ClockOffsetEstimator(interval: .seconds(15))
  let heldNone = estimator.reset()
  #expect(!heldNone)
  let exchange = ClockExchange(
    nodeSentAt: base, coordinatorReceivedAt: base, coordinatorRepliedAt: base, nodeReceivedAt: base + 10)
  let added = estimator.add(exchange, at: .zero)
  #expect(added == .taken(try #require(ClockOffsetSample(exchange))))
  let heldOne = estimator.reset()
  #expect(heldOne)
  #expect(estimator.estimate(at: .zero) == nil)
}

/// The estimate is the bounds' midpoint and its bound half their width, halves of a millisecond included.
@Test(.timeLimit(.minutes(1))) func aSampleIsTheMidpointOfItsBoundsWithinHalfTheirWidth() throws {
  let base: Int64 = 1_800_000_000_000
  let sample = try #require(
    ClockOffsetSample(
      ClockExchange(
        nodeSentAt: base, coordinatorReceivedAt: base + 10, coordinatorRepliedAt: base + 10,
        nodeReceivedAt: base + 21)))
  #expect(sample.offsetMilliseconds == 0.5)
  #expect(sample.boundMilliseconds == 11.5)
  #expect(sample.roundTripMilliseconds == 21)
}

/// A window outside its range is taken as the nearer end, so no setting can make the estimator hold nothing.
@Test(.timeLimit(.minutes(1))) func aWindowOutsideItsRangeIsTakenAsItsNearerEnd() {
  let base: Int64 = 1_800_000_000_000
  func exchange(roundTrip: Int64) -> ClockExchange {
    ClockExchange(
      nodeSentAt: base, coordinatorReceivedAt: base, coordinatorRepliedAt: base,
      nodeReceivedAt: base + roundTrip)
  }
  var none = ClockOffsetEstimator(window: 0, interval: .seconds(15))
  _ = none.add(exchange(roundTrip: 10), at: .zero)
  _ = none.add(exchange(roundTrip: 50), at: .zero)
  #expect(none.estimate(at: .zero)?.sample.roundTripMilliseconds == 50)
  var many = ClockOffsetEstimator(window: 1_000, interval: .seconds(15))
  for roundTrip in [10] + Array(repeating: Int64(50), count: Int(ClockOffsetEstimator.windowRange.upperBound))
  {
    _ = many.add(exchange(roundTrip: roundTrip), at: .zero)
  }
  #expect(many.estimate(at: .zero)?.sample.roundTripMilliseconds == 50)
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeClockOffsetVectors() throws {
  try ClockOffsetVectorFile.encoded(ClockOffsetVectorFile.generated()).write(to: ClockOffsetVectorFile.url)
}

// MARK: - File format

struct ClockOffsetVectorFile: Codable {
  static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/clock-offset.json")

  var description: String
  var samples: [SampleCase]
  var estimates: [EstimateCase]
  var standings: [StandingCase]
  var enrollments: [EnrollmentCase]
  var sessions: [SessionCase]

  /// A device's read of the authority, its four times as a heartbeat exchange's, against its limit in milliseconds;
  /// what it measures of the coordinator's clock less its own, or nothing for times no offset fits.
  struct EnrollmentCase: Codable {
    var name: String
    var exchange: Exchange
    var limitMilliseconds: Int64
    var measure: Measure?

    enum CodingKeys: String, CodingKey {
      case name, exchange, measure
      case limitMilliseconds = "limit_milliseconds"
    }

    /// Within `boundMilliseconds` of `offsetMilliseconds`, strictly; `stops` when certainly beyond the limit.
    struct Measure: Codable, Equatable {
      var offsetMilliseconds: Int64
      var boundMilliseconds: Int64
      var stops: Bool

      enum CodingKeys: String, CodingKey {
        case stops
        case offsetMilliseconds = "offset_milliseconds"
        case boundMilliseconds = "bound_milliseconds"
      }
    }

    init(name: String, exchange: Exchange, limit: Int64 = 5_000, measure: (Int64, Int64, Bool)?) {
      self.name = name
      self.exchange = exchange
      limitMilliseconds = limit
      self.measure = measure.map { Measure(offsetMilliseconds: $0.0, boundMilliseconds: $0.1, stops: $0.2) }
    }

    var mismatches: Bool {
      let measured = EnrollmentClockOffset(exchange.exchange).map {
        Measure(
          offsetMilliseconds: $0.offsetMilliseconds, boundMilliseconds: $0.boundMilliseconds,
          stops: $0.isBeyond(limitMilliseconds))
      }
      return measured != measure
    }
  }

  /// A session handshake: when the initiator read its clock before signing the hello, in Unix milliseconds, how long
  /// its monotonic clock measured until it checked the accept, rounded up, and the accept's `issued_at`, Unix
  /// seconds; and the responder's clock less the initiator's that it shows, in whole seconds, within the bound.
  struct SessionCase: Codable {
    var name: String
    var helloAtMilliseconds: Int64
    var elapsedMilliseconds: Int64
    var acceptIssuedAt: Int64
    var offsetSeconds: Int64
    var boundSeconds: Int64

    enum CodingKeys: String, CodingKey {
      case name
      case helloAtMilliseconds = "hello_at_milliseconds"
      case elapsedMilliseconds = "elapsed_milliseconds"
      case acceptIssuedAt = "accept_issued_at"
      case offsetSeconds = "offset_seconds"
      case boundSeconds = "bound_seconds"
    }

    /// The hello `hello` milliseconds past `base`'s second, the accept `issued` seconds past it.
    init(
      name: String, hello: Int64, elapsed: Int64, issued: Int64, offset: Int64, bound: Int64
    ) {
      self.name = name
      helloAtMilliseconds = ClockOffsetVectorFile.base + hello
      elapsedMilliseconds = elapsed
      acceptIssuedAt = ClockOffsetVectorFile.base / 1_000 + issued
      offsetSeconds = offset
      boundSeconds = bound
    }

    var mismatches: Bool {
      let shown = HandshakeClockOffset(
        helloAtMilliseconds: helloAtMilliseconds, elapsedMilliseconds: elapsedMilliseconds,
        acceptIssuedAt: acceptIssuedAt)
      return shown.offsetSeconds != offsetSeconds || shown.boundSeconds != boundSeconds
    }
  }

  /// One exchange, and the bounds it gives, or none when it is discarded.
  struct SampleCase: Codable {
    var name: String
    var exchange: Exchange
    var sample: Sample?
  }

  /// A run of exchanges, oldest first, through an estimator of `window`, the tolerance's floor and drift, and the
  /// heartbeats' nominal interval, each made when the monotonic clock read its `at`; the estimate it leaves, read
  /// when the monotonic clock reads `estimate_at`, how many exchanges it discarded, and how many started it again.
  struct EstimateCase: Codable {
    var name: String
    var window: Int64
    var floorMilliseconds: Int64
    var driftPartsPerMillion: Int64
    var intervalMilliseconds: Int64
    var exchanges: [Exchange]
    var atMilliseconds: [Int64]
    var estimateAtMilliseconds: Int64
    var estimate: Estimate?
    var discarded: Int
    var restarted: Int

    enum CodingKeys: String, CodingKey {
      case name, window, exchanges, estimate, discarded, restarted
      case floorMilliseconds = "floor_milliseconds"
      case driftPartsPerMillion = "drift_parts_per_million"
      case intervalMilliseconds = "interval_milliseconds"
      case atMilliseconds = "at_milliseconds"
      case estimateAtMilliseconds = "estimate_at_milliseconds"
    }

    /// Exchanges all at once, read as the last is made, unless `at` and `estimateAt` say otherwise.
    init(
      name: String, window: Int64, floorMilliseconds: Int64 = ClockOffsetTolerance.defaultFloorMilliseconds,
      driftPartsPerMillion: Int64 = ClockOffsetTolerance.defaultDriftPartsPerMillion, exchanges: [Exchange],
      at: [Int64]? = nil, estimateAt: Int64? = nil, estimate: Estimate?, discarded: Int, restarted: Int = 0
    ) {
      self.name = name
      self.window = window
      self.floorMilliseconds = floorMilliseconds
      self.driftPartsPerMillion = driftPartsPerMillion
      intervalMilliseconds = 15_000
      self.exchanges = exchanges
      atMilliseconds = at ?? exchanges.map { _ in 0 }
      estimateAtMilliseconds = estimateAt ?? atMilliseconds.last ?? 0
      self.estimate = estimate
      self.discarded = discarded
      self.restarted = restarted
    }
  }

  /// The estimate's sample, and the microseconds each of its bounds is widened by for the clocks' drift since.
  struct Estimate: Codable, Equatable {
    var lowestMilliseconds: Int64
    var highestMilliseconds: Int64
    var roundTripMilliseconds: Int64
    var dispersionMicroseconds: Int64

    enum CodingKeys: String, CodingKey {
      case lowestMilliseconds = "lowest_milliseconds"
      case highestMilliseconds = "highest_milliseconds"
      case roundTripMilliseconds = "round_trip_milliseconds"
      case dispersionMicroseconds = "dispersion_microseconds"
    }

    init(lowest: Int64, highest: Int64, roundTrip: Int64, dispersion: Int64) {
      lowestMilliseconds = lowest
      highestMilliseconds = highest
      roundTripMilliseconds = roundTrip
      dispersionMicroseconds = dispersion
    }

    init(_ estimate: ClockOffsetEstimate) {
      self.init(
        lowest: estimate.sample.lowest, highest: estimate.sample.highest,
        roundTrip: estimate.sample.roundTripMilliseconds, dispersion: estimate.dispersionMicroseconds)
    }
  }

  struct Exchange: Codable {
    var nodeSentAt: Int64
    var coordinatorReceivedAt: Int64
    var coordinatorRepliedAt: Int64
    var nodeReceivedAt: Int64

    enum CodingKeys: String, CodingKey {
      case nodeSentAt = "node_sent_at_milliseconds"
      case coordinatorReceivedAt = "coordinator_received_at_milliseconds"
      case coordinatorRepliedAt = "coordinator_replied_at_milliseconds"
      case nodeReceivedAt = "node_received_at_milliseconds"
    }

    /// `base` plus each offset given.
    init(_ base: Int64, _ sent: Int64, _ received: Int64, _ replied: Int64, _ answered: Int64) {
      nodeSentAt = base + sent
      coordinatorReceivedAt = base + received
      coordinatorRepliedAt = base + replied
      nodeReceivedAt = base + answered
    }

    var exchange: ClockExchange {
      ClockExchange(
        nodeSentAt: nodeSentAt, coordinatorReceivedAt: coordinatorReceivedAt,
        coordinatorRepliedAt: coordinatorRepliedAt, nodeReceivedAt: nodeReceivedAt)
    }

    /// The node's wait less the coordinator's hold, before any check.
    var roundTrip: Int64 { (nodeReceivedAt - nodeSentAt) - (coordinatorRepliedAt - coordinatorReceivedAt) }
  }

  /// The offset, the node's clock less the coordinator's, is strictly between the bounds.
  struct Sample: Codable, Equatable {
    var lowestMilliseconds: Int64
    var highestMilliseconds: Int64
    var roundTripMilliseconds: Int64

    enum CodingKeys: String, CodingKey {
      case lowestMilliseconds = "lowest_milliseconds"
      case highestMilliseconds = "highest_milliseconds"
      case roundTripMilliseconds = "round_trip_milliseconds"
    }

    init(lowest: Int64, highest: Int64, roundTrip: Int64) {
      lowestMilliseconds = lowest
      highestMilliseconds = highest
      roundTripMilliseconds = roundTrip
    }

    init(_ sample: ClockOffsetSample) {
      self.init(lowest: sample.lowest, highest: sample.highest, roundTrip: sample.roundTripMilliseconds)
    }
  }

  static func load() throws -> ClockOffsetVectorFile {
    try JSONDecoder().decode(ClockOffsetVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: ClockOffsetVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() -> [String] {
    let samples = samples.filter { ClockOffsetSample($0.exchange.exchange).map(Sample.init) != $0.sample }
    let estimates = estimates.filter { vectorCase in
      var estimator = ClockOffsetEstimator(
        window: vectorCase.window,
        tolerance: ClockOffsetTolerance(
          floorMilliseconds: vectorCase.floorMilliseconds,
          driftPartsPerMillion: vectorCase.driftPartsPerMillion),
        interval: .milliseconds(vectorCase.intervalMilliseconds))
      let added = zip(vectorCase.exchanges, vectorCase.atMilliseconds).map {
        estimator.add($0.exchange, at: .milliseconds($1))
      }
      let discarded = added.filter { $0 == .discarded }.count
      let restarted = added.filter { if case .restarted = $0 { true } else { false } }.count
      let estimate = estimator.estimate(at: .milliseconds(vectorCase.estimateAtMilliseconds))
      return estimate.map(Estimate.init) != vectorCase.estimate || discarded != vectorCase.discarded
        || restarted != vectorCase.restarted
    }
    let standings = standings.filter { $0.judged != $0.standings }
    let enrollments = enrollments.filter(\.mismatches)
    let sessions = sessions.filter(\.mismatches)
    return samples.map(\.name) + estimates.map(\.name) + standings.map(\.name) + enrollments.map(\.name)
      + sessions.map(\.name)
  }

  static let base: Int64 = 1_800_000_000_000

  static func generated() -> ClockOffsetVectorFile {
    ClockOffsetVectorFile(
      description: """
        Heartbeat exchanges: when the node signed the heartbeat and received the answer, by its clock, and when \
        the coordinator received it and replied, by its clock, each later time measured on its side's monotonic \
        clock, all in Unix milliseconds. Each gives bounds on the node's clock less the coordinator's: strictly \
        more than node_sent - coordinator_received - 1 and strictly less than node_received - coordinator_replied \
        + 1, the 1 for the times' resolution. The estimate is the bounds' midpoint, within half their width, and the \
        round trip their width less 2, never less than 0. An \
        exchange is discarded when no offset is strictly between them, or when a time is outside I-JSON's \
        integer range. Of the latest samples, as many as the window, the estimate is the narrowest, the latest \
        of equally narrow ones, each sample's bounds widened by its dispersion: the drift, in parts per million, \
        of its age by the monotonic clock plus its width, rounded up to the microsecond. A sample whose bounds \
        are further from the estimate's than the floor plus the drift over the time between the two, that time \
        at most the window's span of heartbeats at the interval, starts the window again with that sample \
        alone. See docs/spec/time.md, "Measurement".
        """ + " " + standingDescription + " " + enrollmentDescription + " " + sessionDescription,
      samples: [
        .init(
          name: "clocks that agree, equal delays", exchange: .init(base, 0, 20, 25, 45),
          sample: .init(lowest: -21, highest: 21, roundTrip: 40)),
        .init(
          name: "a node 1.5 s ahead", exchange: .init(base, 0, -1_470, -1_460, 70),
          sample: .init(lowest: 1_469, highest: 1_531, roundTrip: 60)),
        .init(
          name: "a node 4 s behind, slow on the way there", exchange: .init(base, 0, 4_100, 4_102, 112),
          sample: .init(lowest: -4_101, highest: -3_989, roundTrip: 110)),
        .init(
          name: "a midpoint half a millisecond off", exchange: .init(base, 0, 10, 10, 21),
          sample: .init(lowest: -11, highest: 12, roundTrip: 21)),
        .init(
          name: "no time between the nodes", exchange: .init(base, 0, 0, 0, 0),
          sample: .init(lowest: -1, highest: 1, roundTrip: 0)),
        .init(
          name: "a round trip of -1 ms, within the resolution, taken as none",
          exchange: .init(base, 0, 0, 5, 4),
          sample: .init(lowest: -1, highest: 0, roundTrip: 0)),
        .init(name: "a round trip of -2 ms, discarded", exchange: .init(base, 0, 0, 5, 3), sample: nil),
        .init(name: "a round trip of -5 ms, discarded", exchange: .init(base, 0, 0, 10, 5), sample: nil),
        .init(
          name: "a time past 2^53 - 1, discarded",
          exchange: .init(9_007_199_254_740_000, 992, 992, 993, 994), sample: nil),
      ],
      estimates: [
        .init(
          name: "the narrowest of the window",
          window: 8,
          exchanges: [
            .init(base, 0, 100, 102, 200), .init(base, 0, 20, 22, 40), .init(base, 0, 60, 62, 120),
          ],
          estimate: .init(lowest: -21, highest: 19, roundTrip: 38, dispersion: 20), discarded: 0),
        .init(
          name: "the latest of equally narrow ones",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 10, 10, 40)],
          estimate: .init(lowest: -11, highest: 31, roundTrip: 40, dispersion: 21), discarded: 0),
        .init(
          name: "a narrow sample dropped past the window",
          window: 2,
          exchanges: [.init(base, 0, 5, 5, 10), .init(base, 0, 25, 25, 50), .init(base, 0, 40, 40, 80)],
          estimate: .init(lowest: -26, highest: 26, roundTrip: 50, dispersion: 26), discarded: 0),
        .init(
          name: "a window of one, the latest alone",
          window: 1,
          exchanges: [.init(base, 0, 5, 5, 10), .init(base, 0, 25, 25, 50)],
          estimate: .init(lowest: -26, highest: 26, roundTrip: 50, dispersion: 26), discarded: 0),
        .init(
          name: "a discarded exchange leaves the estimate",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 0, 10, 5)],
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40, dispersion: 21), discarded: 1),
        .init(
          name: "a discarded exchange does not take a place in the window",
          window: 1,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 0, 10, 5)],
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40, dispersion: 21), discarded: 1),
        .init(
          name: "nothing but discarded exchanges",
          window: 8,
          exchanges: [.init(base, 0, 0, 10, 5)],
          estimate: nil, discarded: 1),
        .init(
          name: "a sample that shares no offset with the estimate starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -4_980, -4_980, 40)],
          estimate: .init(lowest: 4_979, highest: 5_021, roundTrip: 40, dispersion: 21), discarded: 0,
          restarted: 1),
        .init(
          name: "bounds that only meet are within the floor",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -22, -22, 40)],
          estimate: .init(lowest: 21, highest: 63, roundTrip: 40, dispersion: 21), discarded: 0, restarted: 0),
        .init(
          name: "a gap past the floor starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -28, -28, 40)],
          estimate: .init(lowest: 27, highest: 69, roundTrip: 40, dispersion: 21), discarded: 0, restarted: 1),
        .init(
          name: "a gap within the floor and the drift since is kept",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -34, -34, 40)], at: [0, 15_000],
          estimate: .init(lowest: 33, highest: 75, roundTrip: 40, dispersion: 21), discarded: 0, restarted: 0),
        .init(
          name: "a gap past the floor and the drift since starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -35, -35, 40)], at: [0, 15_000],
          estimate: .init(lowest: 34, highest: 76, roundTrip: 40, dispersion: 21), discarded: 0, restarted: 1),
        .init(
          name: "a tighter tolerance",
          window: 8, floorMilliseconds: 1, driftPartsPerMillion: 100,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -25, -25, 40)], at: [0, 15_000],
          estimate: .init(lowest: 24, highest: 66, roundTrip: 40, dispersion: 5), discarded: 0, restarted: 1),
        .init(
          name: "bounds that overlap by a millisecond are both kept",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -21, -21, 40), .init(base, 0, 50, 50, 100)],
          estimate: .init(lowest: 20, highest: 62, roundTrip: 40, dispersion: 21), discarded: 0, restarted: 0),
        .init(
          name: "a sample is judged against the estimate, not a wider sample",
          window: 8,
          exchanges: [.init(base, 0, 100, 100, 200), .init(base, 0, 5, 5, 10), .init(base, 0, -51, -51, 18)],
          at: [0, 15_000, 30_000],
          estimate: .init(lowest: 50, highest: 70, roundTrip: 18, dispersion: 10), discarded: 0, restarted: 1),
        .init(
          name: "an estimate read later is widened by the drift since",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40)], estimateAt: 15_000,
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40, dispersion: 7_521), discarded: 0),
        .init(
          name: "a narrow sample grown stale loses to a fresh wider one",
          window: 8,
          exchanges: [.init(base, 0, 5, 5, 10), .init(base, 0, 20, 20, 40)], at: [0, 60_000],
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40, dispersion: 21), discarded: 0),
        .init(
          name: "the drift a restart allows stops at the window's span of heartbeats",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -980, -980, 40)], at: [0, 28_800_000],
          estimate: .init(lowest: 979, highest: 1_021, roundTrip: 40, dispersion: 21), discarded: 0,
          restarted: 1),
      ],
      standings: standingCases,
      enrollments: [
        .init(
          name: "a coordinator 4 s ahead, at once", exchange: .init(base, 0, 4_000, 4_000, 0),
          measure: (4_000, 1, false)),
        .init(
          name: "a coordinator ahead, an odd width, a half taken up",
          exchange: .init(base, 0, 1_000, 1_000, 3),
          measure: (999, 3, false)),
        .init(
          name: "a coordinator behind, an odd width, a half taken down",
          exchange: .init(base, 0, -1_000, -1_000, 3), measure: (-1_002, 3, false)),
        .init(
          name: "a coordinator that held the read", exchange: .init(base, 0, 2_000, 2_002, 10),
          measure: (1_996, 5, false)),
        .init(
          name: "a midpoint past the limit, slow in coming, not certainly beyond",
          exchange: .init(base, 0, 8_000, 8_000, 4_000), measure: (6_000, 2_001, false)),
        .init(
          name: "a coordinator 5001 ms ahead, its highest bound at the limit",
          exchange: .init(base, 0, 5_001, 5_001, 0), measure: (5_001, 1, true)),
        .init(
          name: "a coordinator 5001 ms behind, its lowest bound at the limit",
          exchange: .init(base, 0, -5_001, -5_001, 0), measure: (-5_001, 1, true)),
        .init(
          name: "a coordinator 5000 ms ahead, within the limit", exchange: .init(base, 0, 5_000, 5_000, 0),
          measure: (5_000, 1, false)),
        .init(
          name: "a coordinator hours behind, under another limit, an odd width",
          exchange: .init(base, 0, -10_800_000, -10_800_000, 7), limit: 2_000, measure: (-10_800_004, 5, true)
        ),
        .init(
          name: "a hold longer than the wait, no offset fits", exchange: .init(base, 0, 0, 5, 3), measure: nil
        ),
      ],
      sessions: [
        .init(name: "in step, the accept at once", hello: 0, elapsed: 0, issued: 0, offset: 0, bound: 1),
        .init(
          name: "in step, the hello late in its second", hello: 400, elapsed: 0, issued: 0, offset: 0,
          bound: 1),
        .init(name: "an accept 3 s in coming", hello: 0, elapsed: 3_000, issued: 1, offset: 0, bound: 3),
        .init(name: "a responder 45 s ahead", hello: 0, elapsed: 20, issued: 45, offset: 45, bound: 1),
        .init(name: "a responder 30 s behind", hello: 500, elapsed: 0, issued: -30, offset: -30, bound: 1),
        .init(
          name: "a midpoint half a second off, taken up", hello: -1, elapsed: 1, issued: 0, offset: 1,
          bound: 2),
      ])
  }

  static let enrollmentDescription = """
    Enrollments: a device's read of the authority, its times as a heartbeat exchange's, the device as the node. The \
    coordinator's clock less the device's is the negative of the node's less the coordinator's, so strictly between \
    coordinator_replied - node_received - 1 and coordinator_received - node_sent + 1 milliseconds. The offset is \
    their midpoint to the millisecond, a half taken away from zero, and its bound the larger distance from it to \
    either. The device stops when the offset is certainly further than the limit, one bound at or past it, or the \
    other at or past its negative, and measures nothing from times no offset fits. See docs/spec/time.md, \
    "Enrollment".
    """

  static let sessionDescription = """
    Sessions: the initiator reads its clock, in Unix milliseconds, before it signs the hello, and its monotonic \
    clock measures, rounded up to the millisecond, until it checks the accept, whose issued_at is the responder's \
    clock in whole seconds, read in between. The responder's clock less the initiator's is then strictly more than \
    issued_at * 1000 - hello_at - 1 - elapsed and strictly less than issued_at * 1000 + 1000 - hello_at. The offset \
    is the bounds' midpoint to the nearest second, a half taken up, and the bound the whole seconds, rounded up, \
    from it to the further of the two. See docs/spec/time.md, "Sessions".
    """

  static let standingDescription = """
    Standings: readings of the node's clock less the coordinator's, in microseconds, the offset strictly more than \
    lowest and strictly less than highest, or with no highest for a heartbeat whose answer is not yet echoed, each \
    judged against the warn and refuse limits, in milliseconds either way. A reading is beyond a limit when its \
    lowest is at or past it, its highest at or past its negative, or its bounds further apart than twice it; within \
    it when it has both bounds and both are within it, or, for a reading from a heartbeat that carries only its \
    header's whole second, when it is not beyond it. The standing moves to warning after samples readings in a \
    row beyond the warn limit, to refused after as many beyond the refuse limit, and back after as many within the \
    limit crossed: from refused to ok when the run within the warn limit is as long, else to warning. A node that \
    measures starts unmeasured, and leaves it at its first reading within the refuse limit; one that does not \
    starts ok. See docs/spec/time.md, "Limits".
    """

  static let standingCases: [StandingCase] = [
    .init(
      name: "clocks that agree, measured: ok at the first reading within", measuring: true, [.around(0, 20)],
      [.ok]),
    .init(
      name:
        "unmeasured until a reading is within the refuse limit, then warning in its run beyond the warn limit",
      measuring: true, [.ahead(-100), .around(4_990, 20), .around(4_970, 20), .around(4_970, 20)],
      [.unmeasured, .unmeasured, .ok, .warning]),
    .init(
      name: "warning after the run beyond the warn limit, ok after as many back inside",
      Array(repeating: .around(1_500, 50), count: 3) + Array(repeating: .around(0, 20), count: 3),
      [.ok, .ok, .warning, .warning, .warning, .ok]),
    .init(
      name: "a run broken short does not trip",
      [.around(1_500, 50), .around(1_500, 50), .around(0, 20), .around(1_500, 50), .around(1_500, 50)],
      [.ok, .ok, .ok, .ok, .ok]),
    .init(
      name: "refused, then warning back inside the refuse limit only, then ok inside the warn limit",
      Array(repeating: .around(6_000, 50), count: 3) + Array(repeating: .around(2_000, 50), count: 3)
        + Array(repeating: .around(0, 20), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .warning, .warning, .warning, .ok]),
    .init(
      name: "refused, then warning while beyond the warn limit",
      Array(repeating: .around(6_000, 50), count: 3) + Array(repeating: .around(2_000, 50), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .warning]),
    .init(
      name: "refused straight to ok when back inside both limits",
      Array(repeating: .around(6_000, 50), count: 3) + Array(repeating: .around(0, 20), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .ok]),
    .init(
      name: "a reading neither beyond nor within breaks the run back inside",
      Array(repeating: .around(6_000, 50), count: 3) + [.around(5_000, 100)]
        + Array(repeating: .around(0, 20), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .refused, .ok]),
    .init(
      name: "behind by more than the refuse limit", Array(repeating: .around(-30_000, 50), count: 3),
      [.ok, .ok, .refused]),
    .init(
      name: "bounds wider than the refuse limit count as beyond it",
      Array(repeating: .around(0, 6_000), count: 3), [.ok, .ok, .refused]),
    .init(
      name: "bounds wider than the warn limit only warn", Array(repeating: .around(0, 1_500), count: 3),
      [.ok, .ok, .warning]),
    .init(
      name: "one-way readings certainly ahead count toward refusal",
      Array(repeating: .ahead(6_000), count: 3), [.ok, .ok, .refused]),
    .init(
      name: "one-way readings behind show nothing", Array(repeating: .ahead(-30_000), count: 3),
      [.ok, .ok, .ok]),
    .init(
      name: "one-way readings never end a refusal",
      Array(repeating: .around(6_000, 50), count: 3) + Array(repeating: .ahead(0), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .refused]),
    .init(
      name: "header-only readings refuse when certainly ahead, and recover once no longer shown ahead",
      Array(repeating: .header(6_000), count: 3) + [.header(4_000)] + Array(repeating: .header(0), count: 3),
      [.ok, .ok, .refused, .refused, .refused, .warning, .ok]),
    .init(
      name: "header-only readings cannot show a node behind",
      Array(repeating: .header(-30_000), count: 3), [.ok, .ok, .ok]),
    .init(
      name: "a run of one", samples: 1, [.around(6_000, 50), .around(0, 20)], [.refused, .ok]),
    .init(
      name: "an unmeasured node refused after the run beyond the refuse limit", measuring: true,
      Array(repeating: .around(6_000, 50), count: 3), [.unmeasured, .unmeasured, .refused]),
    .init(
      name: "a tighter refuse limit", refuse: 2_000, Array(repeating: .around(2_500, 50), count: 3),
      [.ok, .ok, .refused]),
    .init(
      name: "a lowest bound at the limit is beyond it",
      Array(repeating: .init(lowest: 5_000_000, highest: 5_040_000), count: 3), [.ok, .ok, .refused]),
    .init(
      name: "a lowest bound a microsecond short of the limit is not",
      Array(repeating: .init(lowest: 4_999_999, highest: 5_040_000), count: 3), [.ok, .ok, .warning]),
    .init(
      name: "bounds at the limit are within it", measuring: true,
      [.init(lowest: -5_000_000, highest: 5_000_000)], [.ok]),
    .init(
      name: "bounds a microsecond past the limit are not", measuring: true,
      [.init(lowest: -5_000_000, highest: 5_000_001)], [.unmeasured]),
  ]
}

/// A run of readings judged from a fresh standing under the limits, and the standing after each.
struct StandingCase: Codable {
  var name: String
  var warnMilliseconds: Int64
  var refuseMilliseconds: Int64
  var samples: Int64
  var measuring: Bool
  var readings: [Reading]
  var standings: [String]

  enum CodingKeys: String, CodingKey {
    case name, samples, measuring, readings, standings
    case warnMilliseconds = "warn_milliseconds"
    case refuseMilliseconds = "refuse_milliseconds"
  }

  init(
    name: String, warn: Int64 = 1_000, refuse: Int64 = 5_000, samples: Int64 = 3, measuring: Bool = false,
    _ readings: [Reading], _ standings: [ClockStanding]
  ) {
    self.name = name
    warnMilliseconds = warn
    refuseMilliseconds = refuse
    self.samples = samples
    self.measuring = measuring
    self.readings = readings
    self.standings = standings.map(\.rawValue)
  }

  struct Reading: Codable {
    var lowestMicroseconds: Int64
    var highestMicroseconds: Int64?
    var headerOnly: Bool

    enum CodingKeys: String, CodingKey {
      case lowestMicroseconds = "lowest_microseconds"
      case highestMicroseconds = "highest_microseconds"
      case headerOnly = "header_only"
    }

    init(lowest: Int64, highest: Int64?, headerOnly: Bool = false) {
      lowestMicroseconds = lowest
      highestMicroseconds = highest
      self.headerOnly = headerOnly
    }

    /// More than `offset` milliseconds, from a header's whole second.
    static func header(_ offset: Int64) -> Reading {
      Reading(lowest: offset * 1_000, highest: nil, headerOnly: true)
    }

    /// Within `bound` milliseconds of `offset`.
    static func around(_ offset: Int64, _ bound: Int64) -> Reading {
      Reading(lowest: (offset - bound) * 1_000, highest: (offset + bound) * 1_000)
    }

    /// More than `offset` milliseconds, and no upper bound.
    static func ahead(_ offset: Int64) -> Reading { Reading(lowest: offset * 1_000, highest: nil) }

    var reading: ClockOffsetReading {
      ClockOffsetReading(
        lowestMicroseconds: lowestMicroseconds, highestMicroseconds: highestMicroseconds,
        headerOnly: headerOnly)
    }
  }

  /// The standings the readings leave, judged by the code under test.
  var judged: [String] {
    var judge = ClockStandingJudge(measuring: measuring)
    let limits = ClockOffsetLimits(
      warnMilliseconds: warnMilliseconds, refuseMilliseconds: refuseMilliseconds, samples: samples)
    return readings.map { reading in
      _ = judge.judge(reading.reading, by: limits)
      return judge.standing.rawValue
    }
  }
}

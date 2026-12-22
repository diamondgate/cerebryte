import CerebryteCore
import Foundation
import Testing

// Clock offset vectors (spec/vectors/clock-offset.json, docs/spec/time.md, "Measurement"): the four times of a
// heartbeat exchange, in Unix milliseconds, and the bounds they give the node's clock less the coordinator's, or
// none for an exchange discarded; then runs of exchanges, the estimate each run leaves, and how often it started
// again. The expected values
// are written by hand in the generator below, not computed by the code under test. Regenerate with:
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
/// tolerance, or kept within it.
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
}

/// A reset empties the window, and says whether it held anything.
@Test(.timeLimit(.minutes(1))) func aResetEmptiesTheWindow() throws {
  let base: Int64 = 1_800_000_000_000
  var estimator = ClockOffsetEstimator()
  let heldNone = estimator.reset()
  #expect(!heldNone)
  let exchange = ClockExchange(
    nodeSentAt: base, coordinatorReceivedAt: base, coordinatorRepliedAt: base, nodeReceivedAt: base + 10)
  let added = estimator.add(exchange, at: .zero)
  #expect(added == .taken(try #require(ClockOffsetSample(exchange))))
  let heldOne = estimator.reset()
  #expect(heldOne)
  #expect(estimator.estimate == nil)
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
  var none = ClockOffsetEstimator(window: 0)
  _ = none.add(exchange(roundTrip: 10), at: .zero)
  _ = none.add(exchange(roundTrip: 50), at: .zero)
  #expect(none.estimate?.roundTripMilliseconds == 50)
  var many = ClockOffsetEstimator(window: 1_000)
  for roundTrip in [10] + Array(repeating: Int64(50), count: Int(ClockOffsetEstimator.windowRange.upperBound))
  {
    _ = many.add(exchange(roundTrip: roundTrip), at: .zero)
  }
  #expect(many.estimate?.roundTripMilliseconds == 50)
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

  /// One exchange, and the bounds it gives, or none when it is discarded.
  struct SampleCase: Codable {
    var name: String
    var exchange: Exchange
    var sample: Sample?
  }

  /// A run of exchanges, oldest first, through an estimator of `window` and the tolerance's floor and drift, each
  /// made when the monotonic clock read its `at`; the estimate it leaves, how many exchanges it discarded, and how
  /// many started it again.
  struct EstimateCase: Codable {
    var name: String
    var window: Int64
    var floorMilliseconds: Int64 = ClockOffsetTolerance.defaultFloorMilliseconds
    var driftPartsPerMillion: Int64 = ClockOffsetTolerance.defaultDriftPartsPerMillion
    var exchanges: [Exchange]
    var atMilliseconds: [Int64]
    var estimate: Sample?
    var discarded: Int
    var restarted: Int = 0

    enum CodingKeys: String, CodingKey {
      case name, window, exchanges, estimate, discarded, restarted
      case floorMilliseconds = "floor_milliseconds"
      case driftPartsPerMillion = "drift_parts_per_million"
      case atMilliseconds = "at_milliseconds"
    }

    /// Exchanges 15 s apart, a heartbeat's interval, unless `at` says otherwise.
    init(
      name: String, window: Int64, floorMilliseconds: Int64 = ClockOffsetTolerance.defaultFloorMilliseconds,
      driftPartsPerMillion: Int64 = ClockOffsetTolerance.defaultDriftPartsPerMillion, exchanges: [Exchange],
      at: [Int64]? = nil, estimate: Sample?, discarded: Int, restarted: Int = 0
    ) {
      self.name = name
      self.window = window
      self.floorMilliseconds = floorMilliseconds
      self.driftPartsPerMillion = driftPartsPerMillion
      self.exchanges = exchanges
      atMilliseconds = at ?? exchanges.indices.map { Int64($0) * 15_000 }
      self.estimate = estimate
      self.discarded = discarded
      self.restarted = restarted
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
          driftPartsPerMillion: vectorCase.driftPartsPerMillion))
      let added = zip(vectorCase.exchanges, vectorCase.atMilliseconds).map {
        estimator.add($0.exchange, at: .milliseconds($1))
      }
      let discarded = added.filter { $0 == .discarded }.count
      let restarted = added.filter { if case .restarted = $0 { true } else { false } }.count
      return estimator.estimate.map(Sample.init) != vectorCase.estimate || discarded != vectorCase.discarded
        || restarted != vectorCase.restarted
    }
    return (samples.map(\.name) + estimates.map(\.name))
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
        of equally narrow ones. A sample whose bounds are further from the estimate's than the floor plus the \
        drift over the time between the two, by the monotonic clock, starts the window again with that sample \
        alone. See docs/spec/time.md, "Measurement".
        """,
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
          estimate: .init(lowest: -21, highest: 19, roundTrip: 38), discarded: 0),
        .init(
          name: "the latest of equally narrow ones",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 10, 10, 40)],
          estimate: .init(lowest: -11, highest: 31, roundTrip: 40), discarded: 0),
        .init(
          name: "a narrow sample dropped past the window",
          window: 2,
          exchanges: [.init(base, 0, 5, 5, 10), .init(base, 0, 25, 25, 50), .init(base, 0, 40, 40, 80)],
          estimate: .init(lowest: -26, highest: 26, roundTrip: 50), discarded: 0),
        .init(
          name: "a window of one, the latest alone",
          window: 1,
          exchanges: [.init(base, 0, 5, 5, 10), .init(base, 0, 25, 25, 50)],
          estimate: .init(lowest: -26, highest: 26, roundTrip: 50), discarded: 0),
        .init(
          name: "a discarded exchange leaves the estimate",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 0, 10, 5)],
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40), discarded: 1),
        .init(
          name: "a discarded exchange does not take a place in the window",
          window: 1,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, 0, 10, 5)],
          estimate: .init(lowest: -21, highest: 21, roundTrip: 40), discarded: 1),
        .init(
          name: "nothing but discarded exchanges",
          window: 8,
          exchanges: [.init(base, 0, 0, 10, 5)],
          estimate: nil, discarded: 1),
        .init(
          name: "a sample that shares no offset with the estimate starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -4_980, -4_980, 40)],
          estimate: .init(lowest: 4_979, highest: 5_021, roundTrip: 40), discarded: 0, restarted: 1),
        .init(
          name: "bounds that only meet are within the floor",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -22, -22, 40)], at: [0, 0],
          estimate: .init(lowest: 21, highest: 63, roundTrip: 40), discarded: 0, restarted: 0),
        .init(
          name: "a gap past the floor starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -28, -28, 40)], at: [0, 0],
          estimate: .init(lowest: 27, highest: 69, roundTrip: 40), discarded: 0, restarted: 1),
        .init(
          name: "a gap within the floor and the drift since is kept",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -34, -34, 40)],
          estimate: .init(lowest: 33, highest: 75, roundTrip: 40), discarded: 0, restarted: 0),
        .init(
          name: "a gap past the floor and the drift since starts the window again",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -35, -35, 40)],
          estimate: .init(lowest: 34, highest: 76, roundTrip: 40), discarded: 0, restarted: 1),
        .init(
          name: "a tighter tolerance",
          window: 8, floorMilliseconds: 1, driftPartsPerMillion: 100,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -25, -25, 40)],
          estimate: .init(lowest: 24, highest: 66, roundTrip: 40), discarded: 0, restarted: 1),
        .init(
          name: "bounds that overlap by a millisecond are both kept",
          window: 8,
          exchanges: [.init(base, 0, 20, 20, 40), .init(base, 0, -21, -21, 40), .init(base, 0, 50, 50, 100)],
          estimate: .init(lowest: 20, highest: 62, roundTrip: 40), discarded: 0, restarted: 0),
        .init(
          name: "a sample is judged against the estimate, not a wider sample",
          window: 8,
          exchanges: [.init(base, 0, 100, 100, 200), .init(base, 0, 5, 5, 10), .init(base, 0, -51, -51, 18)],
          estimate: .init(lowest: 50, highest: 70, roundTrip: 18), discarded: 0, restarted: 1),
      ])
  }
}

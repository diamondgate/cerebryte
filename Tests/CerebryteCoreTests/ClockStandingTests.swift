import CerebryteCore
import Testing

/// An estimate's reading is its sample's bounds, each widened by its dispersion.
@Test(.timeLimit(.minutes(1))) func anEstimatesReadingIsItsBoundsWidenedByItsDispersion() throws {
  let base: Int64 = 1_800_000_000_000
  var estimator = ClockOffsetEstimator(interval: .seconds(15))
  _ = estimator.add(
    ClockExchange(
      nodeSentAt: base, coordinatorReceivedAt: base + 20, coordinatorRepliedAt: base + 20,
      nodeReceivedAt: base + 40),
    at: .zero)
  let estimate = try #require(estimator.estimate(at: .seconds(15)))
  let reading = ClockOffsetReading(estimate)
  #expect(reading.lowestMicroseconds == -21_000 - estimate.dispersionMicroseconds)
  #expect(reading.highestMicroseconds == 21_000 + estimate.dispersionMicroseconds)
  #expect(estimate.dispersionMicroseconds > 0)
}

/// A heartbeat not yet echoed bounds the offset from below only: it was received after it was sent, less the
/// times' resolution.
@Test(.timeLimit(.minutes(1))) func aOneWayReadingBoundsTheOffsetFromBelowOnly() {
  let reading = ClockOffsetReading(sentAt: 1_800_000_006_000, receivedAt: 1_800_000_000_000)
  #expect(reading == ClockOffsetReading(lowestMicroseconds: 5_999_000, highestMicroseconds: nil))
  #expect(reading.isBeyond(5_000))
  #expect(!reading.isWithin(60_000))
  let extreme = ClockOffsetReading(sentAt: .max, receivedAt: -1)
  #expect(extreme.lowestMicroseconds == .max)
}

/// A heartbeat with only its header's whole second was signed at its start or later.
@Test(.timeLimit(.minutes(1))) func aWholeSecondReadingStartsAtItsSecond() {
  let reading = ClockOffsetReading(issuedAt: 1_800_000_006, receivedAt: 1_800_000_000_000)
  #expect(
    reading == ClockOffsetReading(lowestMicroseconds: 5_999_000, highestMicroseconds: nil, headerOnly: true))
  #expect(ClockOffsetReading(issuedAt: .max, receivedAt: 0).lowestMicroseconds == .max - 1_000)
}

/// Bounds too far apart to subtract are beyond every limit.
@Test(.timeLimit(.minutes(1))) func boundsTooFarApartToSubtractAreBeyondEveryLimit() {
  let reading = ClockOffsetReading(lowestMicroseconds: .min, highestMicroseconds: .max)
  #expect(reading.isBeyond(60_000))
  #expect(!reading.isWithin(60_000))
}

/// The vault's limits only tighten the fleet's, a refuse limit is never below the warn limit, and a heartbeat with
/// only its whole-second time is judged at 2 s or more.
@Test(.timeLimit(.minutes(1))) func limitsOnlyTightenAndWholeSecondsAreJudgedAtTwoSecondsOrMore() {
  let fleet = ClockOffsetLimits(warnMilliseconds: 1_000, refuseMilliseconds: 5_000, samples: 3)
  let vault = ClockOffsetLimits(warnMilliseconds: 3_000, refuseMilliseconds: 2_000, samples: 1)
  #expect(vault.refuseMilliseconds == 3_000)
  let tightened = fleet.tightened(
    to: ClockOffsetLimits(warnMilliseconds: 500, refuseMilliseconds: 2_000, samples: 1))
  #expect(tightened == ClockOffsetLimits(warnMilliseconds: 500, refuseMilliseconds: 2_000, samples: 3))
  #expect(
    fleet.tightened(to: ClockOffsetLimits(warnMilliseconds: 9_000, refuseMilliseconds: 9_000, samples: 1))
      == fleet)
  #expect(
    tightened.forWholeSeconds
      == ClockOffsetLimits(warnMilliseconds: 2_000, refuseMilliseconds: 2_000, samples: 3))
  #expect(
    fleet.forWholeSeconds == ClockOffsetLimits(warnMilliseconds: 2_000, refuseMilliseconds: 5_000, samples: 3)
  )
  #expect(ClockOffsetLimits(warnMilliseconds: 1_000, refuseMilliseconds: 1_000, samples: 0).samples == 1)
}

/// A judgment returns the standing it moved to, and nothing when it moved none.
@Test(.timeLimit(.minutes(1))) func aJudgmentReturnsOnlyAMove() {
  let limits = ClockOffsetLimits(warnMilliseconds: 1_000, refuseMilliseconds: 5_000, samples: 1)
  var judge = ClockStandingJudge(measuring: true)
  let agreeing = ClockOffsetReading(lowestMicroseconds: -20_000, highestMicroseconds: 20_000)
  let first = judge.judge(agreeing, by: limits)
  let second = judge.judge(agreeing, by: limits)
  #expect(first == .ok)
  #expect(second == nil)
}

/// Only `unmeasured` and `refused` withhold work.
@Test(.timeLimit(.minutes(1))) func onlyUnmeasuredAndRefusedWithholdWork() {
  #expect(ClockStanding.allCases.filter(\.withholdsWork) == [.unmeasured, .refused])
}

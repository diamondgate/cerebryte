/// Where a node's clock stands against the coordinator's offset limits (docs/spec/time.md, "Limits"). Raw values
/// are stable, on the wire and as metric labels.
public enum ClockStanding: String, Sendable, CaseIterable {
  /// Not yet seen certainly within the refuse limit since the coordinator started: no new work.
  case unmeasured
  case ok
  /// Beyond the warn limit: work goes on, and an alert is raised.
  case warning
  /// Beyond the refuse limit: no new work.
  case refused

  /// Whether the node is given no new work in this standing.
  public var withholdsWork: Bool {
    switch self {
    case .unmeasured, .refused: true
    case .ok, .warning: false
    }
  }
}

/// The limits a node's clock offset is judged by, in milliseconds either way, and how many readings in a row move
/// its standing.
package struct ClockOffsetLimits: Equatable, Sendable {
  package let warnMilliseconds: Int64
  package let refuseMilliseconds: Int64
  package let samples: Int64

  /// The refuse limit is never below the warn limit, nor the count below 1.
  package init(warnMilliseconds: Int64, refuseMilliseconds: Int64, samples: Int64) {
    self.warnMilliseconds = warnMilliseconds
    self.refuseMilliseconds = max(refuseMilliseconds, warnMilliseconds)
    self.samples = max(samples, 1)
  }

  /// The least of each limit here and in `other`, which can only tighten them.
  package func tightened(to other: ClockOffsetLimits) -> ClockOffsetLimits {
    ClockOffsetLimits(
      warnMilliseconds: min(warnMilliseconds, other.warnMilliseconds),
      refuseMilliseconds: min(refuseMilliseconds, other.refuseMilliseconds), samples: samples)
  }

  /// The limits a heartbeat that carries only its whole-second header time is judged by: none under 2 s, since that
  /// time may be up to a second early (docs/spec/time.md, "Limits").
  package var forWholeSeconds: ClockOffsetLimits {
    ClockOffsetLimits(
      warnMilliseconds: max(warnMilliseconds, Self.wholeSecondsFloorMilliseconds),
      refuseMilliseconds: max(refuseMilliseconds, Self.wholeSecondsFloorMilliseconds), samples: samples)
  }

  package static let wholeSecondsFloorMilliseconds: Int64 = 2_000
}

/// What one heartbeat shows of a node's clock less the coordinator's, in microseconds: strictly more than `lowest`
/// and, when known, strictly less than `highest`. A heartbeat whose answer is not yet echoed shows only the lower
/// bound.
package struct ClockOffsetReading: Equatable, Sendable {
  package let lowestMicroseconds: Int64
  package let highestMicroseconds: Int64?
  /// From a heartbeat that carries only its header's whole second, as every heartbeat of its node does: no reading
  /// of it can show the node behind, nor within a limit, so it is back inside one once no longer shown beyond it.
  package let headerOnly: Bool

  package init(lowestMicroseconds: Int64, highestMicroseconds: Int64?, headerOnly: Bool = false) {
    self.lowestMicroseconds = lowestMicroseconds
    self.highestMicroseconds = highestMicroseconds
    self.headerOnly = headerOnly
  }

  /// The estimate's bounds, each widened by its dispersion.
  package init(_ estimate: ClockOffsetEstimate) {
    self.init(
      lowestMicroseconds: saturatingSum(
        microseconds(milliseconds: estimate.sample.lowest), -estimate.dispersionMicroseconds),
      highestMicroseconds: saturatingSum(
        microseconds(milliseconds: estimate.sample.highest), estimate.dispersionMicroseconds))
  }

  /// A heartbeat signed at `sentAt` by the node's clock and received at `receivedAt` by the coordinator's, Unix
  /// milliseconds: it was received after it was sent, so the offset is more than their difference, less the
  /// times' resolution.
  package init(sentAt: Int64, receivedAt: Int64) {
    let (difference, overflowed) = sentAt.subtractingReportingOverflow(receivedAt)
    self.init(
      lowestMicroseconds: overflowed
        ? (sentAt < 0 ? .min : .max) : saturatingSum(microseconds(milliseconds: difference), -1_000),
      highestMicroseconds: nil)
  }

  /// A heartbeat whose body carries no time of its own, signed within the whole second `issuedAt`, Unix seconds, so
  /// at its start or later.
  package init(issuedAt: Int64, receivedAt: Int64) {
    let (sentAt, overflowed) = issuedAt.multipliedReportingOverflow(by: 1_000)
    let lowest = ClockOffsetReading(
      sentAt: overflowed ? (issuedAt < 0 ? .min : .max) : sentAt, receivedAt: receivedAt)
    self.init(lowestMicroseconds: lowest.lowestMicroseconds, highestMicroseconds: nil, headerOnly: true)
  }

  /// Whether the offset is certainly further than `limit` milliseconds either way, or its bounds are so wide that
  /// they cannot show it within the limit: a node cannot keep work by widening its own bounds.
  package func isBeyond(_ limit: Int64) -> Bool {
    let limit = microseconds(milliseconds: limit)
    guard let highest = highestMicroseconds else { return lowestMicroseconds >= limit }
    let (width, overflowed) = highest.subtractingReportingOverflow(lowestMicroseconds)
    return lowestMicroseconds >= limit || highest <= -limit || overflowed
      || width > saturatingSum(limit, limit)
  }

  /// Whether the offset is certainly no further than `limit` milliseconds either way; for a header-only reading,
  /// whether it is not shown beyond it.
  package func isWithin(_ limit: Int64) -> Bool {
    if headerOnly { return !isBeyond(limit) }
    let limit = microseconds(milliseconds: limit)
    guard let highest = highestMicroseconds else { return false }
    return lowestMicroseconds >= -limit && highest <= limit
  }
}

/// A node's standing, moved by its readings (docs/spec/time.md, "Limits"): `warning` after `samples` readings in a
/// row beyond the warn limit, `refused` after as many beyond the refuse limit, and back after as many within the
/// limit crossed. A reading neither certainly beyond nor certainly within a limit breaks both runs against it, and
/// moves nothing. A node first heard since the coordinator started that measures its offset is `unmeasured` until a
/// reading is within the refuse limit; one that does not starts `ok`.
package struct ClockStandingJudge: Equatable, Sendable {
  package private(set) var standing: ClockStanding
  private var beyondWarn: Int64 = 0
  private var beyondRefuse: Int64 = 0
  private var withinWarn: Int64 = 0
  private var withinRefuse: Int64 = 0

  package init(measuring: Bool) { standing = measuring ? .unmeasured : .ok }

  /// Takes one reading under `limits`, and returns the standing it moved to, or nil when it moved none.
  package mutating func judge(_ reading: ClockOffsetReading, by limits: ClockOffsetLimits) -> ClockStanding? {
    func counted(_ run: Int64, _ holds: Bool) -> Int64 { holds ? run + 1 : 0 }
    beyondWarn = counted(beyondWarn, reading.isBeyond(limits.warnMilliseconds))
    beyondRefuse = counted(beyondRefuse, reading.isBeyond(limits.refuseMilliseconds))
    withinWarn = counted(withinWarn, reading.isWithin(limits.warnMilliseconds))
    withinRefuse = counted(withinRefuse, reading.isWithin(limits.refuseMilliseconds))
    let before = standing
    let warned = beyondWarn >= limits.samples
    if beyondRefuse >= limits.samples {
      standing = .refused
    } else {
      switch standing {
      case .unmeasured where reading.isWithin(limits.refuseMilliseconds): standing = warned ? .warning : .ok
      case .ok where warned: standing = .warning
      case .warning where withinWarn >= limits.samples: standing = .ok
      case .refused where withinRefuse >= limits.samples:
        standing = withinWarn >= limits.samples ? .ok : .warning
      default: break
      }
    }
    return standing == before ? nil : standing
  }
}

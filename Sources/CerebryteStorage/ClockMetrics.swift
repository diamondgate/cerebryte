import CerebryteMetrics

// The clock guard's families (docs/operations.md, "Time sync"), recorded alike by the coordinator and the worker.

extension MetricRegistry {
  /// Gauges the guard's state, its mark and how far the system clock is behind it.
  public func exportClock(_ status: ClockStatus) {
    let current = ClockStateLabel(status.state)
    for state in ClockStateLabel.allCases {
      set(MetricCatalog.clockState, to: state == current ? 1 : 0, labels: [LabelValue(state)])
    }
    set(MetricCatalog.clockHighWaterTimestampSeconds, to: Double(status.highWater))
    set(MetricCatalog.clockBehindSeconds, to: Double(status.behindSeconds))
  }

  /// Counts each event written to the guard's event log, by kind.
  public func countClockEvents(_ events: [ClockEvent]) {
    for event in events {
      increment(MetricCatalog.clockEventsTotal, labels: [LabelValue(ClockEventLabel(event.kind))])
    }
  }

  /// Counts what the guard's readings met: samples taken again, and readings that ran out of tries.
  public func countClockReads(_ reads: ClockReads) {
    if reads.retries > 0 { increment(MetricCatalog.clockReadRetriesTotal, by: UInt64(reads.retries)) }
    if reads.exhausted > 0 { increment(MetricCatalog.clockReadExhaustedTotal, by: UInt64(reads.exhausted)) }
  }
}

extension ClockStateLabel {
  public init(_ state: ClockState) {
    switch state {
    case .ok: self = .ok
    case .holding: self = .holding
    case .behind: self = .behind
    case .unconfirmed: self = .unconfirmed
    case .quarantined: self = .quarantined
    }
  }
}

extension ClockEventLabel {
  public init(_ kind: ClockEvent.Kind) {
    switch kind {
    case .started: self = .started
    case .stateChanged: self = .stateChanged
    case .steppedForward: self = .steppedForward
    case .startUnconfirmed: self = .startUnconfirmed
    case .restored: self = .restored
    case .driftDetected: self = .driftDetected
    case .stepVetoed: self = .stepVetoed
    case .stepAdopted: self = .stepAdopted
    case .resetApplied: self = .resetApplied
    case .quarantineCompleted: self = .quarantineCompleted
    }
  }
}

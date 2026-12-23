/// Where an attempt this worker admitted stands. Stored as the raw value.
public enum AttemptPhase: String, Sendable, CaseIterable {
  /// Verified and admitted; the start not yet sent.
  case admitted
  /// The start sent; its answer not yet known.
  case startRequested = "start_requested"
  /// Told `started`, by the start's answer or a heartbeat reply; execution not yet begun.
  case toldStarted = "told_started"
  case executing
  /// Ended; its result waits in the outbox.
  case finished
  /// Never run, and told to stop, not asked to start while the clock refused new work, or told started after its
  /// spec expired; its refusal waits in the outbox.
  case refusing
  /// Its result was answered.
  case reported
  /// Never run, and nothing to report: the offer was withdrawn, lapsed or refused at start.
  case dropped
  /// Stopped on the coordinator's word for a newer attempt or another node; nothing to report.
  case fenced

  /// The moves an attempt may make; every other is refused.
  private static let moves: [AttemptPhase: Set<AttemptPhase>] = [
    .admitted: [.startRequested, .dropped, .refusing],
    .startRequested: [.toldStarted, .dropped, .refusing],
    .toldStarted: [.executing, .finished, .refusing, .fenced],
    .executing: [.finished, .fenced],
    .finished: [.reported],
    .refusing: [.reported],
  ]

  public func canMove(to next: AttemptPhase) -> Bool { Self.moves[self]?.contains(next) ?? false }

  /// Phases that hold the attempt's resources: admitted and not yet ended.
  static let holdingResources: Set<AttemptPhase> = [.admitted, .startRequested, .toldStarted, .executing]
}

/// A move the phase table does not allow: a defect in the engine, never a coordinator's doing.
public enum AttemptPhaseError: Error, Equatable, Sendable {
  case notAllowed(from: AttemptPhase, to: AttemptPhase)
}

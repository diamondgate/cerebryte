import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// A `clock-reset` the coordinator holds for its node's heartbeats (docs/spec/time.md, "Reset").
struct HeldClockReset: Equatable, Sendable {
  let contentHash: Data
  let nodeID: String
  let replacesHighWater: Int64
  let issuedAt: Int64
  let expiresAt: Int64
  /// Exact bytes, as published.
  let encoded: Data

  init(_ verified: VerifiedClockReset) {
    contentHash = verified.object.contentHash
    nodeID = verified.body.nodeID
    replacesHighWater = verified.body.replacesHighWater
    issuedAt = verified.object.header.issuedAt
    expiresAt = verified.object.header.expiresAt
    encoded = verified.object.encoded
  }

  init(row: Row) throws {
    contentHash = try row.blob(0)
    nodeID = try row.text(1)
    replacesHighWater = try row.integer(2)
    issuedAt = try row.integer(3)
    expiresAt = try row.integer(4)
    encoded = try row.blob(5)
  }

  /// Whether `clock`, reported in a heartbeat, shows its node applied this reset: it names this reset, which its
  /// node signs only once it has applied it. A lower mark alone is no proof: a heartbeat signed while the node's
  /// clock ran ahead, and withheld, reports one too.
  func isApplied(by clock: HeartbeatClock) -> Bool { clock.appliedReset == contentHash }
}

/// What publishing a reset of another node's mark came to: held for that node's heartbeat answers.
public struct ClockResetHolding: Equatable, Sendable {
  public let nodeID: String
  public let replacesHighWater: Int64
  public let contentHash: Data
  /// False for a copy already held, which changes nothing.
  public let isNew: Bool
}

extension JobQueue {
  /// Verifies a `clock-reset` against the current roster, as its node will: its signers, its body, and every check
  /// a signed object gets except its times and replay, which its node judges against its raw clock. The path's node
  /// must be the one it names. Anyone who can reach the API can ask for it, so it runs off the queue, as a roster's
  /// verification does; outside a session, `admission` bounds the check of its signatures.
  public nonisolated func verifyClockReset(
    _ encoded: Data, for nodeID: String, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) throws(QueueRejection) -> VerifiedClockReset {
    guard let held = gate.roster.current else { throw .rosterUnavailable }
    let check = { [gate] () throws(QueueRejection) -> VerifiedClockReset in
      do throws(ClockResetRejection) {
        return try ClockResetVerifier(
          fleetID: gate.roster.fleet.fleetID, trust: gate.roster.fleet.rosters, clock: gate.clock
        ).verify(encoded, current: held.roster, highestEpochSeen: held.highestEpochSeen)
      } catch {
        throw .clockReset(error)
      }
    }
    let verified = try verifying(.publishClockReset, by: admission, check)
    guard verified.body.nodeID == nodeID else { throw .pathBodyMismatch }
    return verified
  }

  /// Holds a reset of another node's mark for that node's heartbeat answers, append-only: refused unless it is
  /// valid by the coordinator's clock and names an active `node` identity of the current roster, and, while that
  /// node's floor is ahead of the coordinator's time, unless it was signed since the coordinator's latest reset was
  /// applied, as its heartbeats below the floor must name (docs/spec/time.md, "Claims and heartbeats signed before
  /// a reset"). A copy already held changes nothing. It is verified off the queue. Outside a session, `admission`
  /// bounds the check of its signatures, and its authority is charged as it is held, which charges no identity's
  /// budget.
  public nonisolated func holdClockReset(
    _ encoded: Data, for nodeID: String, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> ClockResetHolding {
    try await hold(
      try verifyClockReset(encoded, for: nodeID, outsideASession: admission), for: nodeID,
      admission: admission)
  }

  private func hold(
    _ verified: VerifiedClockReset, for nodeID: String, admission: (any OutsideSessionAdmission)?
  ) throws(QueueRejection) -> ClockResetHolding {
    let now = self.now
    if let late = verified.object.header.validityRejection(at: now) { throw .object(late) }
    guard let roster = gate.roster.current?.roster,
      roster.document.identities.first(where: { $0.id == nodeID })?.kind == .node,
      Self.isActive(nodeID, in: roster, at: now)
    else { throw .notFound }
    if let latest = latestClockReset(), verified.object.header.issuedAt < latest.appliedAt,
      let floor = try read({ try RequestFloorStore.floor(of: nodeID, in: $0) }), floor > now
    {
      throw .resetPredatesCoordinatorReset
    }
    let reset = HeldClockReset(verified)
    let isNew = try write { connection in
      guard try connection.clockReset(withHash: reset.contentHash) == nil else { return false }
      // Its signers are the reset's authority, whatever identity names them.
      try admission?.charge(.authority)
      try connection.holdClockReset(reset, at: now)
      return true
    }
    if isNew { metrics.increment(MetricCatalog.clockResetPublishedTotal) }
    return ClockResetHolding(
      nodeID: nodeID, replacesHighWater: reset.replacesHighWater, contentHash: reset.contentHash, isNew: isNew
    )
  }

  /// The reset to relay to `node`, whose heartbeat reports `clock`: the newest held that replaces exactly the mark it
  /// reports, while it says it is `behind` and the reset is still valid by the coordinator's clock.
  func relayedClockReset(
    to node: String, reporting clock: HeartbeatClock, at now: Int64, in connection: Connection
  ) throws -> Data? {
    guard clock.state == .behind else { return nil }
    return try connection.clockResets(of: node).last {
      $0.replacesHighWater == clock.highWater && now <= $0.expiresAt
    }?.encoded
  }

  /// Whether `node`'s heartbeat, issued before its last accepted one, is accepted all the same: it names a reset
  /// held for its node, which no heartbeat has yet reported applied (docs/spec/time.md, "Reset"). Its node's clock
  /// was ahead of true time when the last one was signed.
  func acceptsAfterReset(
    from node: String, reporting clock: HeartbeatClock, in connection: Connection
  ) throws -> Bool {
    try connection.unreportedClockResets(of: node).contains { $0.isApplied(by: clock) }
  }

  /// Records, for the reset held for `node` that this accepted heartbeat names and no heartbeat has yet reported,
  /// that the node applied it. It is then never relayed again, and no later heartbeat is accepted for it before the
  /// node's last. A heartbeat that names no reset applied reports none.
  func recordClockResetReports(
    from node: String, reporting clock: HeartbeatClock, issuedAt: Int64, at now: Int64,
    in connection: Connection
  ) throws {
    guard clock.appliedReset != nil else { return }
    for reset in try connection.unreportedClockResets(of: node) where reset.isApplied(by: clock) {
      try connection.recordClockResetReport(
        of: reset.contentHash, reportedHighWater: clock.highWater, heartbeatIssuedAt: issuedAt, at: now)
    }
  }
}

extension Connection {
  func clockReset(withHash contentHash: Data) throws -> HeldClockReset? {
    try row(
      """
      SELECT content_hash, node_id, replaces_high_water, issued_at, expires_at, object
      FROM clock_resets WHERE content_hash = ?1
      """, [.blob(contentHash)], HeldClockReset.init(row:))
  }

  /// The resets held for `node`, oldest first by issue.
  func clockResets(of node: String) throws -> [HeldClockReset] {
    try rows(
      """
      SELECT content_hash, node_id, replaces_high_water, issued_at, expires_at, object
      FROM clock_resets WHERE node_id = ?1 ORDER BY issued_at, received_at, content_hash
      """, [.text(node)], HeldClockReset.init(row:))
  }

  func unreportedClockResets(of node: String) throws -> [HeldClockReset] {
    try rows(
      """
      SELECT content_hash, node_id, replaces_high_water, issued_at, expires_at, object
      FROM clock_resets WHERE node_id = ?1
        AND NOT EXISTS (SELECT 1 FROM clock_reset_reports WHERE content_hash = clock_resets.content_hash)
      ORDER BY issued_at, received_at, content_hash
      """, [.text(node)], HeldClockReset.init(row:))
  }

  func holdClockReset(_ reset: HeldClockReset, at now: Int64) throws {
    try run(
      """
      INSERT INTO clock_resets (content_hash, node_id, replaces_high_water, issued_at, expires_at, object,
        received_at)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
      """,
      .blob(reset.contentHash), .text(reset.nodeID), .integer(reset.replacesHighWater),
      .integer(reset.issuedAt),
      .integer(reset.expiresAt), .blob(reset.encoded), .integer(now))
  }

  func recordClockResetReport(
    of contentHash: Data, reportedHighWater: Int64, heartbeatIssuedAt: Int64, at now: Int64
  ) throws {
    try run(
      """
      INSERT INTO clock_reset_reports (content_hash, reported_high_water, heartbeat_issued_at, received_at)
      VALUES (?1, ?2, ?3, ?4)
      """,
      .blob(contentHash), .integer(reportedHighWater), .integer(heartbeatIssuedAt), .integer(now))
  }
}

/// Something dated ahead of the coordinator's new time that the quarantine after a reset dropped.
public struct DroppedAhead: Equatable, Sendable {
  public let objectType: ObjectType
  public let issuedAt: Int64
  /// The node whose prekey it was; nil for the authority's enrollment prekey, the checkpoint and the relay admission.
  public let nodeID: String?
}

/// A time the coordinator stamped by its own clock while it ran ahead, brought back to the new time: the column,
/// as `table.column`, and how many rows.
public struct MovedAhead: Equatable, Sendable {
  public let column: String
  public let count: Int

  public init(column: String, count: Int) {
    self.column = column
    self.count = count
  }
}

/// What the coordinator's quarantine changed in the queue (docs/spec/time.md, "Quarantine").
public struct DatedAhead: Equatable, Sendable {
  public let dropped: [DroppedAhead]
  public let moved: [MovedAhead]
}

extension JobQueue {
  /// The queue's part of the coordinator's quarantine after `reset` (docs/spec/time.md, "Quarantine"), in one
  /// transaction:
  ///
  /// - keeps, for each node, the latest `issued_at` of a claim or heartbeat taken from it as its floor for `reset`:
  ///   one signed no later is refused from then on, but for a heartbeat naming a reset of its node signed since
  ///   (docs/spec/time.md, "Claims and heartbeats signed before a reset");
  /// - drops every prekey of a node, the authority's enrollment prekey, the checkpoint and the relay admission held
  ///   when issued more than the clock tolerance after the coordinator's time: each would keep a newer genuine one
  ///   out. A node whose prekey is dropped is told it holds none, and publishes its current one again;
  /// - brings back every time of a live job, attempt or node the coordinator stamped by its own clock after the new
  ///   time, which only a clock that ran ahead stamped. A running attempt's start moves back by `lowered`, how far
  ///   `reset` lowered the mark, so it keeps the runtime it has had, never to after the new time; another time
  ///   something started at becomes the new time; an offer's timeout keeps its window, counted from the new time.
  ///   Then the times held in memory, the queue's own start among them, the same way.
  public func quarantineDatedAhead(after reset: LatestReset?) throws(QueueRejection) -> DatedAhead {
    let now = self.now
    let limit = now + SignedObjectVerifier.clockTolerance
    let lowered = reset?.lowered ?? 0
    let (dropped, moved) = try write { connection -> ([DroppedAhead], [MovedAhead]) in
      if let reset { try RequestFloorStore.keepFloors(for: reset.hash, in: connection) }
      let prekeys = try connection.rows(
        "SELECT node_id, issued_at FROM node_prekeys WHERE issued_at > ?1 ORDER BY node_id", [.integer(limit)]
      ) { DroppedAhead(objectType: .prekey, issuedAt: try $0.integer(1), nodeID: try $0.text(0)) }
      try connection.run("DELETE FROM node_prekeys WHERE issued_at > ?1", .integer(limit))
      let authority = try connection.rows(
        "SELECT issued_at FROM enrollment_prekey WHERE issued_at > ?1", [.integer(limit)]
      ) { DroppedAhead(objectType: .enrollmentPrekey, issuedAt: try $0.integer(0), nodeID: nil) }
      try connection.run("DELETE FROM enrollment_prekey WHERE issued_at > ?1", .integer(limit))
      let checkpoint = try RosterStore.dropCheckpoint(issuedAfter: limit, in: connection).map {
        DroppedAhead(objectType: .rosterCheckpoint, issuedAt: $0, nodeID: nil)
      }
      let admission = try connection.dropRelayAdmission(issuedAfter: limit).map {
        DroppedAhead(objectType: .relayAdmission, issuedAt: $0, nodeID: nil)
      }
      var dropped = prekeys
      dropped.append(contentsOf: authority)
      if let checkpoint { dropped.append(checkpoint) }
      if let admission { dropped.append(admission) }
      return (dropped, try Self.bringBack(to: now, loweredBy: lowered, in: connection))
    }
    if dropped.contains(where: { $0.objectType == .rosterCheckpoint }) { checkpoint = nil }
    if dropped.contains(where: { $0.objectType == .relayAdmission }) { relayAdmission = nil }
    startedAt = min(startedAt, now)
    nodeMetrics.withLock { $0.bringBack(to: now) }
    for node in prekeyMissing.keys where prekeyMissing[node].map({ $0.since > now }) == true {
      prekeyMissing[node]?.since = now
    }
    return DatedAhead(dropped: dropped, moved: moved)
  }

  /// The stored times of what is still live that the coordinator stamped after `now`. An ended job or attempt keeps
  /// its times, as its history does: nothing judges them again. Each lands at or before `now`, so carrying the
  /// quarantine out again moves nothing further.
  private static func bringBack(
    to now: Int64, loweredBy lowered: Int64, in connection: Connection
  ) throws -> [MovedAhead] {
    let at = SQLiteValue.integer(now)
    let statements: [(String, StaticString, [SQLiteValue])] = [
      (
        "nodes.last_heartbeat_received_at",
        "UPDATE nodes SET last_heartbeat_received_at = ?1 WHERE last_heartbeat_received_at > ?1", [at]
      ),
      // SQLite reads every right-hand side from the row as it was, so the window is the offer's own.
      (
        "attempts.offered_at",
        """
        UPDATE attempts SET offer_expires_at = ?1 + (offer_expires_at - offered_at), offered_at = ?1
        WHERE state IN ('offered', 'running') AND offered_at > ?1
        """, [at]
      ),
      // The coordinator stamped the start by its guarded time, never past the mark the reset replaced, so moved
      // back by as far as the reset lowered it, it lands no later than the new mark.
      (
        "attempts.started_at",
        "UPDATE attempts SET started_at = min(started_at - ?2, ?1) WHERE state = 'running' AND started_at > ?1",
        [at, .integer(lowered)]
      ),
      // Placement orders a band's jobs by submission, so a live job submitted ahead would wait behind every one
      // submitted since the reset. Those brought back are ordered among themselves by job id.
      (
        "jobs.submitted_at",
        """
        UPDATE jobs SET submitted_at = ?1
        WHERE state NOT IN ('succeeded', 'failed', 'canceled', 'expired') AND submitted_at > ?1
        """, [at]
      ),
      // A back-off moved back by as far as the reset lowered the mark could still end after the new time, and the
      // quarantine carried out again would move it back a second time, so it ends at the new time instead.
      (
        "jobs.not_before",
        """
        UPDATE jobs SET not_before = ?1
        WHERE state NOT IN ('succeeded', 'failed', 'canceled', 'expired') AND not_before > ?1
        """, [at]
      ),
    ]
    var moved: [MovedAhead] = []
    for (column, sql, values) in statements {
      try connection.run(sql, values)
      if connection.changes > 0 { moved.append(MovedAhead(column: column, count: connection.changes)) }
    }
    return moved
  }
}

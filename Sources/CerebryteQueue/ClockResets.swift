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

  /// Whether `clock`, reported in a heartbeat issued at `issuedAt`, shows this reset's node no longer holds the mark
  /// it replaces: lower, since nothing but a reset lowers a mark, and reported no earlier than a node that applied
  /// it can sign, so a heartbeat from before the reset never counts.
  func isReplaced(by clock: HeartbeatClock, issuedAt heartbeatIssuedAt: Int64) -> Bool {
    clock.highWater < replacesHighWater && heartbeatIssuedAt >= issuedAt - JobQueue.resetAgreementBound
  }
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
  /// How far ahead of a node's raw clock a reset it applies may have been issued at most: the widest backwards
  /// limit a node may be set to. A heartbeat a node signs after applying a reset is issued no earlier than this
  /// before the reset.
  static let resetAgreementBound = ClockGuardSettings.backwardsLimitRange.upperBound

  /// Verifies a `clock-reset` against the current roster, as its node will: its signers, its body, and every check
  /// a signed object gets except its times and replay, which its node judges against its raw clock. The path's node
  /// must be the one it names.
  public func verifyClockReset(_ encoded: Data, for nodeID: String) throws(QueueRejection)
    -> VerifiedClockReset
  {
    guard let held = gate.roster.current else { throw .rosterUnavailable }
    let verified: VerifiedClockReset
    do {
      verified = try ClockResetVerifier(
        fleetID: gate.roster.fleet.fleetID, trust: gate.roster.fleet.rosters, clock: gate.clock
      ).verify(encoded, current: held.roster, highestEpochSeen: held.highestEpochSeen)
    } catch {
      throw .clockReset(error)
    }
    guard verified.body.nodeID == nodeID else { throw .pathBodyMismatch }
    return verified
  }

  /// Holds a reset of another node's mark for that node's heartbeat answers, append-only: refused unless it is
  /// valid by the coordinator's clock and names an active `node` identity of the current roster. A copy already held
  /// changes nothing.
  public func holdClockReset(_ encoded: Data, for nodeID: String) throws(QueueRejection) -> ClockResetHolding
  {
    let verified = try verifyClockReset(encoded, for: nodeID)
    let now = self.now
    if let late = verified.object.header.validityRejection(at: now) { throw .object(late) }
    guard let roster = gate.roster.current?.roster,
      roster.document.identities.first(where: { $0.id == nodeID })?.kind == .node,
      Self.isActive(nodeID, in: roster, at: now)
    else { throw .notFound }
    let reset = HeldClockReset(verified)
    let isNew = try write { connection in
      guard try connection.clockReset(withHash: reset.contentHash) == nil else { return false }
      try connection.holdClockReset(reset, at: now)
      return true
    }
    if isNew { metrics.increment(MetricCatalogue.clockResetPublishedTotal) }
    return ClockResetHolding(
      nodeID: nodeID, replacesHighWater: reset.replacesHighWater, contentHash: reset.contentHash, isNew: isNew
    )
  }

  /// The reset to relay to `node`, whose heartbeat reports `clock`: the newest held that replaces exactly the mark it
  /// reports, while it says it is `behind` and the reset is still valid by the coordinator's clock.
  func relayedClockReset(
    to node: String, reporting clock: HeartbeatClock?, at now: Int64, in connection: Connection
  ) throws -> Data? {
    guard let clock, clock.state == .behind else { return nil }
    return try connection.clockResets(of: node).last {
      $0.replacesHighWater == clock.highWater && now <= $0.expiresAt
    }?.encoded
  }

  /// Whether `node`'s heartbeat, issued at `issuedAt` before its last accepted one, is accepted all the same: its
  /// node applied a reset held for it that no heartbeat has yet reported, and this heartbeat reports the lower mark
  /// (docs/spec/time.md, "Reset"). Its node's clock was ahead of true time when the last one was signed.
  func acceptsAfterReset(
    from node: String, reporting clock: HeartbeatClock?, issuedAt: Int64, in connection: Connection
  ) throws -> Bool {
    guard let clock else { return false }
    return try connection.unreportedClockResets(of: node).contains {
      $0.isReplaced(by: clock, issuedAt: issuedAt)
    }
  }

  /// Records, for each reset held for `node` that no heartbeat has yet reported, that this accepted heartbeat
  /// reports the node no longer holds the mark it replaces. Each is then never relayed again, and no later
  /// heartbeat is accepted for it before the node's last.
  func recordClockResetReports(
    from node: String, reporting clock: HeartbeatClock?, issuedAt: Int64, at now: Int64,
    in connection: Connection
  ) throws {
    guard let clock else { return }
    for reset in try connection.unreportedClockResets(of: node)
    where reset.isReplaced(by: clock, issuedAt: issuedAt) {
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
  /// The node whose prekey it was; nil for the authority's enrollment prekey and the checkpoint.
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
  /// The queue's part of the coordinator's quarantine (docs/spec/time.md, "Quarantine"), in one transaction:
  ///
  /// - drops every prekey of a node, the authority's enrollment prekey and the checkpoint held when issued more
  ///   than the clock tolerance after the coordinator's time: each would keep a newer genuine one out. A node whose
  ///   prekey is dropped is told it holds none, and publishes its current one again;
  /// - brings back every time of a live job, attempt or node the coordinator stamped by its own clock after the new
  ///   time, which only a clock that ran ahead stamped. A time something started at becomes the new time; an
  ///   offer's timeout keeps its window, counted from the new time. Then the times held in memory, the queue's own
  ///   start among them, the same way.
  public func quarantineDatedAhead() throws(QueueRejection) -> DatedAhead {
    let now = self.now
    let limit = now + SignedObjectVerifier.clockTolerance
    let (dropped, moved) = try write { connection -> ([DroppedAhead], [MovedAhead]) in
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
      var dropped = prekeys
      dropped.append(contentsOf: authority)
      if let checkpoint { dropped.append(checkpoint) }
      return (dropped, try Self.bringBack(to: now, in: connection))
    }
    if dropped.contains(where: { $0.objectType == .rosterCheckpoint }) { checkpoint = nil }
    startedAt = min(startedAt, now)
    nodeMetrics.withLock { $0.bringBack(to: now) }
    for node in prekeyMissing.keys where prekeyMissing[node].map({ $0.since > now }) == true {
      prekeyMissing[node]?.since = now
    }
    return DatedAhead(dropped: dropped, moved: moved)
  }

  /// The stored times of what is still live that the coordinator stamped after `now`. An ended job or attempt keeps
  /// its times, as its history does: nothing judges them again.
  private static func bringBack(to now: Int64, in connection: Connection) throws -> [MovedAhead] {
    let at = SQLiteValue.integer(now)
    let statements: [(String, StaticString)] = [
      (
        "nodes.last_heartbeat_received_at",
        "UPDATE nodes SET last_heartbeat_received_at = ?1 WHERE last_heartbeat_received_at > ?1"
      ),
      // SQLite reads every right-hand side from the row as it was, so the window is the offer's own.
      (
        "attempts.offered_at",
        """
        UPDATE attempts SET offer_expires_at = ?1 + (offer_expires_at - offered_at), offered_at = ?1
        WHERE state IN ('offered', 'running') AND offered_at > ?1
        """
      ),
      (
        "attempts.started_at",
        "UPDATE attempts SET started_at = ?1 WHERE state = 'running' AND started_at > ?1"
      ),
      // Placement orders a band's jobs by submission, so a live job submitted ahead would wait behind every one
      // submitted since the reset. Those brought back are ordered among themselves by job id.
      (
        "jobs.submitted_at",
        """
        UPDATE jobs SET submitted_at = ?1
        WHERE state NOT IN ('succeeded', 'failed', 'cancelled', 'expired') AND submitted_at > ?1
        """
      ),
      (
        "jobs.not_before",
        """
        UPDATE jobs SET not_before = ?1
        WHERE state NOT IN ('succeeded', 'failed', 'cancelled', 'expired') AND not_before > ?1
        """
      ),
    ]
    var moved: [MovedAhead] = []
    for (column, sql) in statements {
      try connection.run(sql, at)
      if connection.changes > 0 { moved.append(MovedAhead(column: column, count: connection.changes)) }
    }
    return moved
  }
}

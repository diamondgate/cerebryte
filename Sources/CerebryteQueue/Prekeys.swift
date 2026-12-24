import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation
import Synchronization

/// A node's prekey as the coordinator holds it: the newest valid one it published (docs/spec/job-queue.md,
/// "Prekeys"). The coordinator adds no authority to it: a submitter checks the signed bytes against its own roster.
public struct HeldPrekey: Equatable, Sendable {
  public let node: String
  /// The prekey object's unique id, which a box names the prekey by.
  public let prekeyID: UUID
  /// Unix seconds.
  public let issuedAt: Int64
  /// Unix seconds.
  public let expiresAt: Int64
  /// The epoch it was signed under.
  public let epoch: UInt64
  /// The signed `prekey`, exact bytes.
  public let encoded: Data

  /// Whether the coordinator still serves it at `now`: until the end of the second 120 s past its expiry, as a
  /// check at receipt would take it.
  func isFresh(at now: Int64) -> Bool { now <= SignedObjectHeader.lastFreshSecond(expiringAt: expiresAt) }

  /// The rule a submitter's recipient selection applies between two prekeys of one node: the later issued, then
  /// the later expiring, then the greater id, then the greater bytes, so the order they arrive in never matters.
  func isNewer(than other: HeldPrekey) -> Bool {
    if issuedAt != other.issuedAt { return issuedAt > other.issuedAt }
    if expiresAt != other.expiresAt { return expiresAt > other.expiresAt }
    if prekeyID != other.prekeyID { return other.prekeyID.bytes.lexicographicallyPrecedes(prekeyID.bytes) }
    return other.encoded.lexicographicallyPrecedes(encoded)
  }
}

/// What publishing a prekey did.
public struct PrekeyPublication: Equatable, Sendable {
  /// The unique id of the prekey published.
  public let published: UUID
  /// The prekey held for its node now: the one published, or a newer one held already.
  public let held: HeldPrekey
}

/// Why the coordinator stopped holding a prekey. Raw values are stable log and metric labels.
public enum PrekeyDropReason: String, Equatable, Sendable {
  /// Past its expiry and the clock tolerance.
  case expired
  /// Signed under an epoch the roster has left: every verifier would refuse it as `stale_epoch`.
  case epochRaised = "epoch_raised"
  /// Its node is no longer an active `node` identity of the roster.
  case nodeNotActive = "node_not_active"
}

/// Something the queue did on its own that the operator's log should show, but that is no alert.
public enum QueueNotice: Equatable, Sendable {
  case prekeyDropped(node: String, prekeyID: UUID, reason: PrekeyDropReason)
  /// The sweep could not read the database to refresh the metrics' gauges, or a standing moved but the nodes'
  /// liveness could not be read to check the refused share; the gauges and the share keep their last values.
  case metricsRefreshFailed(reason: String)
  /// A node's metrics report was refused once its signature verified, so the node is known.
  case metricsReportRefused(node: String, reason: String)
  /// A node's clock standing moved (docs/spec/time.md, "Limits").
  case clockStandingChanged(node: String, from: ClockStanding, to: ClockStanding, figures: ClockOffsetFigures)
  /// The offers a node held as its standing turned `refused` could not be ended, for the queue's `reason`.
  case clockOffsetOffersKept(node: String, reason: String)
  /// A heartbeat signed at `issuedAt`, before `lastTaken`, the last heartbeat taken from `node`, was refused as
  /// stale, but its signed clock was `holding` or `behind` a mark at `highWater`, at or past `lastTaken`: the
  /// node's clock was set back, and the heartbeat counted toward its liveness alone (docs/spec/job-queue.md, "Node
  /// liveness").
  case heartbeatCredited(node: String, issuedAt: Int64, lastTaken: Int64, highWater: Int64)
  /// A heartbeat signed by `node` at `issuedAt` was refused for its time, `reason`, `expired` or `not_yet_valid`, but
  /// a recent frame of the node's own session carried it, so it counted toward the node's liveness alone
  /// (docs/spec/job-queue.md, "Node liveness").
  case heartbeatCreditedInSession(node: String, issuedAt: Int64, reason: String)
  /// A heartbeat from `node` that would have counted toward its liveness could not be recorded, for the queue's
  /// `reason`; it was refused all the same.
  case heartbeatCreditFailed(node: String, reason: String)
  /// The node, for which `node_liveness_credited` was raised, no longer lives on credits alone, for `reason`.
  case nodeLivenessCreditedCleared(node: String, reason: CreditedLivenessEnd)
  /// A storage error the queue answered as `store_unavailable`: the SQLite kind and extended result code, nil for
  /// an error that is not SQLite's, and its message cut to ``storeErrorMessageLimit``. SQLite's message may quote
  /// statement text but never a bound value, so nothing of the request is in it. Of each kind one is noticed per
  /// window; `suppressed` is the number of its kind not noticed since the last.
  case storeError(kind: String, code: Int32?, message: String, suppressed: Int)
  /// The share of measured nodes standing `refused` is no longer past its threshold after it was raised.
  case clockOffsetRefusedShareCleared(refused: Int64, measured: Int64)
  /// An alive node has been heard `unmeasured` for `unmeasuredSeconds`, longer than `afterSeconds`, so it is
  /// offered no work. Noticed once, until the node is forgotten.
  case nodeClockUnmeasured(node: String, unmeasuredSeconds: Int64, afterSeconds: Int64)
  /// No node is left `unmeasured` past its time after `clock_unmeasured_nodes` was raised.
  case clockUnmeasuredNodesCleared
}

extension QueueNotice {
  /// The longest message a ``storeError(kind:code:message:)`` carries, in characters.
  public static let storeErrorMessageLimit = 200

  /// The notice for `error`, the failure the queue answers as `store_unavailable`.
  public static func storeError(_ error: any Error, suppressed: Int) -> QueueNotice {
    let sqlite = error as? SQLiteError
    return .storeError(
      kind: sqlite?.kind.rawValue ?? "other", code: sqlite?.code,
      message: String("\(sqlite?.message ?? "\(error)")".prefix(storeErrorMessageLimit)),
      suppressed: suppressed)
  }
}

/// One of the queue's sealing checks, which run after the work they follow and never hold it up.
public enum SealingCheck: String, Sendable, CaseIterable {
  case dropPrekeys = "drop_prekeys"
  case nodesWithoutPrekey = "nodes_without_prekey"
  case jobsWithoutRecipient = "jobs_without_recipient"
}

extension JobQueue {
  /// By default an alive node that may run jobs goes two heartbeat intervals without a valid prekey before
  /// `node_without_prekey` is raised: time for its worker to publish one after a reply shows it held none.
  public static let defaultNodeWithoutPrekeyAfter: Int64 = 2 * JobObjects.heartbeatInterval
  /// From two heartbeat intervals, so a worker has time to publish, to an hour.
  public static let nodeWithoutPrekeyAfterRange: ClosedRange<Int64> = 30...3_600

  /// Holds a node's signed `prekey` if it is the newest the coordinator has for that node, and answers which one it
  /// holds. Any active node may publish its own, authorized by its own signature: no grant is needed
  /// (docs/permissions.md). The coordinator checks it as every node's request, and as a submitter would: one
  /// identity signature by an active `node`, the audience `fleet`, at most 172 800 s, and a public key a box can be
  /// sealed to. The same prekey published again is answered with what is held.
  public nonisolated func publishPrekey(_ encoded: Data) async throws(QueueRejection) -> PrekeyPublication {
    do throws(QueueRejection) {
      let request = try gate.check(
        encoded, as: .prekey, from: [.node], body: PrekeyBody.self, audience: RosterVerifier.audience,
        maximumLifetimes: [.prekey: PrekeyVerifier.maximumLifetime])
      guard request.object.header.presenceSigner == nil else { throw .prekey(.signersNotAuthorized) }
      do {
        _ = try request.body.sealablePublicKey()
      } catch {
        throw .prekey(error)
      }
      let publication = try await publishPrekey(request)
      metrics.increment(
        MetricCatalog.prekeyPublicationsTotal,
        labels: [LabelValue(HandlingResult.accepted), LabelValue(Reason.none)])
      return publication
    } catch {
      metrics.increment(
        MetricCatalog.prekeyPublicationsTotal,
        labels: [LabelValue(HandlingResult.refused), LabelValue(Reason(token: error.reason))])
      throw error
    }
  }

  func publishPrekey(_ request: CheckedRequest<PrekeyBody>) throws(QueueRejection) -> PrekeyPublication {
    try requireCheckedUnderCurrentRoster(request)
    let header = request.object.header
    let published = HeldPrekey(
      node: request.signer.id, prekeyID: header.uniqueID, issuedAt: header.issuedAt,
      expiresAt: header.expiresAt,
      epoch: header.epoch, encoded: request.encoded)
    let keep = { (connection: Connection) throws -> PrekeyPublication in
      if let held = try connection.prekey(of: published.node), !published.isNewer(than: held) {
        return PrekeyPublication(published: published.prekeyID, held: held)
      }
      try connection.savePrekey(published)
      return PrekeyPublication(published: published.prekeyID, held: published)
    }
    // A repeat, or a copy recorded first, is the same statement again: kept if it is still the newest, so a node
    // whose coordinator lost its prekey (a restore) can publish the same one again.
    if let publication = try accept(request, { connection, _ in try keep(connection) }) { return publication }
    return try write(keep)
  }

  /// The prekey held for `node` that the coordinator still serves at `now`, if any.
  func servedPrekey(of node: String, under roster: VerifiedRoster, at now: Int64, in connection: Connection)
    throws -> HeldPrekey?
  {
    guard let held = try connection.prekey(of: node),
      Self.dropReason(for: held, under: roster, at: now) == nil
    else { return nil }
    return held
  }

  /// Why `prekey` is no longer to be held under `roster` at `now`, or nil while it is.
  static func dropReason(for prekey: HeldPrekey, under roster: VerifiedRoster, at now: Int64)
    -> PrekeyDropReason?
  {
    if prekey.epoch < roster.document.epoch { return .epochRaised }
    guard isActive(prekey.node, in: roster, at: now),
      roster.document.identities.first(where: { $0.id == prekey.node })?.kind == .node
    else { return .nodeNotActive }
    return prekey.isFresh(at: now) ? nil : .expired
  }

  /// The sweep's sealing checks, after its own work: prekeys dropped, then nodes without one and jobs without a
  /// recipient raised. Each failure is raised, never thrown: what is served never depends on them, since the
  /// directory and heartbeat replies leave out a prekey to be dropped themselves, and the next sweep runs them
  /// again.
  func sweepSealing(under roster: VerifiedRoster, at now: Int64) {
    checkSealing(.dropPrekeys) { () throws(QueueRejection) in try dropPrekeys(under: roster, at: now) }
    checkSealing(.nodesWithoutPrekey) { () throws(QueueRejection) in
      try raiseNodesWithoutPrekey(under: roster, at: now)
    }
    checkSealing(.jobsWithoutRecipient) { () throws(QueueRejection) in
      try raiseJobsWithoutRecipient(under: roster, at: now)
    }
  }

  /// Runs the sealing check `check`. A failure is counted and, instead of being thrown, raised as
  /// `sealing_check_failed`, once until the check next succeeds.
  func checkSealing(_ check: SealingCheck, _ body: () throws(QueueRejection) -> Void) {
    do {
      try body()
      failingSealingChecks.remove(check)
    } catch {
      metrics.increment(
        MetricCatalog.sealingChecksFailedTotal, labels: [LabelValue(SealingCheckLabel(check))])
      if failingSealingChecks.insert(check).inserted {
        alerts(.sealingCheckFailed(check: check, reason: error.reason))
      }
    }
  }

  /// Drops every held prekey `roster` no longer allows at `now`, and notes each.
  func dropPrekeys(under roster: VerifiedRoster, at now: Int64) throws(QueueRejection) {
    let dropped = try write { connection in
      var dropped: [QueueNotice] = []
      for prekey in try connection.prekeys() {
        guard let reason = Self.dropReason(for: prekey, under: roster, at: now) else { continue }
        try connection.deletePrekey(of: prekey.node)
        dropped.append(.prekeyDropped(node: prekey.node, prekeyID: prekey.prekeyID, reason: reason))
      }
      return dropped
    }
    dropped.forEach(notices)
  }

  /// Raises `node_without_prekey` once for each alive node that may run jobs and has held no valid prekey for
  /// ``nodeWithoutPrekeyAfter`` seconds, measured from when the queue first saw it without one. A node that publishes
  /// one, stops being alive or loses the grant starts over.
  func raiseNodesWithoutPrekey(under roster: VerifiedRoster, at now: Int64) throws(QueueRejection) {
    let grants = GrantEvaluator(roster: roster)
    let without = try read { connection in
      var without: [String] = []
      for node in try connection.nodes()
      where node.liveness == .alive
        && grants.holds(.nodeJobsRun, by: node.nodeID, evidence: .none, at: now) == .allowed
      {
        if try servedPrekey(of: node.nodeID, under: roster, at: now, in: connection) == nil {
          without.append(node.nodeID)
        }
      }
      return without
    }
    let missing = Set(without)
    prekeyMissing = prekeyMissing.filter { missing.contains($0.key) }
    for node in without {
      var absence = prekeyMissing[node] ?? PrekeyAbsence(since: now)
      if !absence.raised, now - absence.since >= nodeWithoutPrekeyAfter {
        absence.raised = true
        alerts(.nodeWithoutPrekey(node: node, missingSeconds: now - absence.since))
      }
      prekeyMissing[node] = absence
    }
  }
}

/// Since when an alive node has had no valid prekey, and whether that was raised.
struct PrekeyAbsence: Sendable {
  var since: Int64
  var raised = false
}

extension Connection {
  func prekey(of node: String) throws -> HeldPrekey? {
    try row(
      "SELECT node_id, prekey_id, issued_at, expires_at, epoch, object FROM node_prekeys WHERE node_id = ?1",
      [.text(node)], heldPrekey)
  }

  func prekeys() throws -> [HeldPrekey] {
    try rows(
      "SELECT node_id, prekey_id, issued_at, expires_at, epoch, object FROM node_prekeys ORDER BY node_id",
      [], heldPrekey)
  }

  func savePrekey(_ prekey: HeldPrekey) throws {
    try run(
      """
      INSERT INTO node_prekeys (node_id, prekey_id, issued_at, expires_at, epoch, object)
      VALUES (?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT (node_id) DO UPDATE SET prekey_id = ?2, issued_at = ?3, expires_at = ?4, epoch = ?5, object = ?6
      """,
      .text(prekey.node), .blob(prekey.prekeyID.bytes), .integer(prekey.issuedAt), .integer(prekey.expiresAt),
      .integer(Int64(clamping: prekey.epoch)), .blob(prekey.encoded))
  }

  func deletePrekey(of node: String) throws {
    try run("DELETE FROM node_prekeys WHERE node_id = ?1", .text(node))
  }

  private func heldPrekey(_ row: Row) throws -> HeldPrekey {
    guard let id = UUID(exactly: try row.blob(1)) else { throw CorruptRow() }
    return HeldPrekey(
      node: try row.text(0), prekeyID: id, issuedAt: try row.integer(2), expiresAt: try row.integer(3),
      epoch: UInt64(clamping: try row.integer(4)), encoded: try row.blob(5))
  }
}

extension UUID {
  /// The UUID whose RFC 9562 bytes these are; nil unless there are exactly 16.
  init?(exactly bytes: Data) {
    guard bytes.count == 16 else { return nil }
    let b = [UInt8](bytes)
    self.init(
      uuid: (
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
      ))
  }
}

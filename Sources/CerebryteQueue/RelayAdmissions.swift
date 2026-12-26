import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// The `relay-admission` record the coordinator holds (docs/spec/relay.md, "Admission"): the newest the vault signed
/// for the current roster, kept for the relay that roster names.
public struct HeldRelayAdmission: Equatable, Sendable {
  public let record: VerifiedRelayAdmission
  /// Unix seconds, from its header.
  public let expiresAt: Int64
}

/// What publishing a relay admission record came to.
public struct RelayAdmissionPublication: Equatable, Sendable {
  /// The record held, which is the one published.
  public let held: HeldRelayAdmission
  /// The id of the relay its audience names: the current roster's.
  public let relayID: String
  /// False for a repeat of the record held, which changes nothing.
  public let kept: Bool
}

/// A published record that passed every check against the roster and the record held as it was checked.
enum RelayAdmissionCheck: Sendable {
  /// Above the record held: it replaces it once recorded.
  case newer(CheckedRelayAdmission)
  /// The record held again, under its own or other signature bytes.
  case repeated(VerifiedRelayAdmission)
}

extension JobQueue {
  /// Keeps a signed `relay-admission` record of the current roster if it is newer than the one held, or answers a
  /// repeat of the one held, which changes nothing (docs/spec/relay.md, "Admission"). Verified off the queue, as a
  /// checkpoint is; outside a session, `admission` bounds the check of its signatures, and its authority is charged as
  /// it is kept, which charges no identity's budget. A refusal after its signatures verified is raised, once per
  /// content hash, unless the record could be a copy of a genuine one.
  public nonisolated func publishRelayAdmission(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> RelayAdmissionPublication {
    guard let head = gate.roster.current else { throw .rosterUnavailable }
    let held = await relayAdmission?.record
    let checked = try verifying(.publishRelayAdmission, by: admission) { () throws(QueueRejection) in
      checkRelayAdmission(encoded, against: head, held: held)
    }
    return try await hold(checked, encoded: encoded, checkedAgainst: head.roster, admission: admission)
  }

  /// The exact bytes of the relay admission record held, expired or not, for the relay to be given; nil when none is.
  public func heldRelayAdmission() -> Data? { relayAdmission?.record.encoded }

  /// Every check of a published record against `trust` and `held`, as a first copy and, refused as `replayed`, as a
  /// repeat of `held`. Counts and raises nothing: the record held may have changed since `held` was read.
  nonisolated func checkRelayAdmission(
    _ encoded: Data, against trust: RosterHolder.Trust, held: VerifiedRelayAdmission?
  ) -> Result<RelayAdmissionCheck, RelayAdmissionRejection> {
    do throws(RelayAdmissionRejection) {
      do {
        return .success(
          .newer(
            try relayAdmissions.check(
              encoded, current: trust.roster, highestEpochSeen: trust.highestEpochSeen, held: held)))
      } catch .object(.replayed) {
        return .success(
          .repeated(
            try relayAdmissions.checkRepeat(
              encoded, current: trust.roster, highestEpochSeen: trust.highestEpochSeen, held: held)))
      }
    } catch {
      return .failure(error)
    }
  }

  /// Keeps a record checked against `head`, or answers a repeat; a refusal is counted and raised here, against the
  /// record held now. A roster adopted since dropped the record held, so the record is checked again against the
  /// roster held now. Otherwise only the record held may have changed since: a record refused as `replayed` that is
  /// now the one held was kept meanwhile, a repeat; and a newer one is ordered against it again inside the transaction
  /// that records it, so of two newer records checked at once, the second kept is kept only above the first, and is
  /// refused otherwise, its replay record rolled back.
  func hold(
    _ result: Result<RelayAdmissionCheck, RelayAdmissionRejection>, encoded: Data,
    checkedAgainst head: VerifiedRoster, admission: (any OutsideSessionAdmission)?
  ) throws(QueueRejection) -> RelayAdmissionPublication {
    guard let current = gate.roster.current else { throw .rosterUnavailable }
    var result = result
    if current.roster.contentHash != head.contentHash {
      result = checkRelayAdmission(encoded, against: current, held: relayAdmission?.record)
    }
    let roster = current.roster
    let check: RelayAdmissionCheck
    switch result {
    case .success(let checked):
      check = checked
    case .failure(.object(.replayed)):
      guard let held = relayAdmission,
        held.record.contentHash == (try? SignedObject(parsing: encoded))?.contentHash
      else { throw refused(.object(.replayed), of: encoded, against: roster, source: .publish) }
      check = .repeated(held.record)
    case .failure(let rejection):
      throw refused(rejection, of: encoded, against: roster, source: .publish)
    }
    // Every check passed, so the roster names a relay.
    guard let relay = roster.document.relay else { throw .relayAdmission(.noRelay) }
    let newer: CheckedRelayAdmission
    switch check {
    case .repeated(let repeated):
      guard let held = relayAdmission, repeated.order(againstHeld: held.record) == .repeat else {
        throw refused(
          Self.refusal(ordering: repeated, against: relayAdmission?.record), of: encoded, against: roster,
          source: .publish)
      }
      return RelayAdmissionPublication(held: held, relayID: relay.id, kept: false)
    case .newer(let checked):
      newer = checked
    }
    // A copy of it, other signature bytes or the same, was kept since this one was checked.
    if let held = relayAdmission, held.record.contentHash == newer.object.contentHash {
      return RelayAdmissionPublication(held: held, relayID: relay.id, kept: false)
    }
    let now = self.now
    let kept = try write { connection -> HeldRelayAdmission in
      // Its signer is the vault, whatever identity names it.
      try admission?.charge(.authority)
      let record: VerifiedRelayAdmission
      do throws(RelayAdmissionRejection) {
        record = try relayAdmissions.commit(newer) { key, retainUntil, at in
          try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
        }
        // The record held changes only in this actor's turns, each of which writes it before it ends, so this
        // orders the record against the one stored.
        if record.order(againstHeld: relayAdmission?.record) != .newer {
          throw Self.refusal(ordering: record, against: relayAdmission?.record)
        }
      } catch {
        throw refused(error, of: encoded, against: roster, source: .publish)
      }
      let held = HeldRelayAdmission(record: record, expiresAt: newer.object.header.expiresAt)
      try connection.keepRelayAdmission(held, at: now)
      if record.acceptedUnderDevelopmentKey {
        try connection.recordDevelopmentKeyAcceptance(
          signer: Self.developmentKeySigner, uniqueID: newer.object.header.uniqueID.bytes,
          objectType: .relayAdmission, at: now)
      }
      return held
    }
    relayAdmission = kept
    metrics.increment(MetricCatalog.relayAdmissionKeptTotal)
    return RelayAdmissionPublication(held: kept, relayID: relay.id, kept: true)
  }

  /// Why `record` is refused against `held` when it is not the order it was checked in, as the verifier refuses it.
  private static func refusal(
    ordering record: VerifiedRelayAdmission, against held: VerifiedRelayAdmission?
  ) -> RelayAdmissionRejection {
    switch record.order(againstHeld: held) {
    case .older: .staleAdmission
    case .conflict: .admissionConflict
    case .newer, .repeat: .object(.replayed)
    }
  }

  /// Counts `rejection` of `encoded`, raises it when it raises an alert and it is the first raise of that object, and
  /// gives the queue's refusal for it.
  private nonisolated func refused(
    _ rejection: RelayAdmissionRejection, of encoded: Data, against roster: VerifiedRoster,
    source: RosterSource
  ) -> QueueRejection {
    countRelayAdmissionRefusal(rejection.reason, source: source)
    let object = try? SignedObject(parsing: encoded)
    if raisesAlert(rejection, of: encoded, parsed: object, against: roster), isFirstRaise(of: object) {
      alerts(.relayAdmissionRefused(reason: rejection.reason, source: source))
    }
    return .relayAdmission(rejection)
  }

  /// The verifier's rule, which raises nothing for a record naming an older roster, as it cannot tell a copy of a
  /// genuine one; the stored chain can, so one that cannot be a copy is raised.
  private nonisolated func raisesAlert(
    _ rejection: RelayAdmissionRejection, of encoded: Data, parsed object: SignedObject?,
    against roster: VerifiedRoster
  ) -> Bool {
    guard rejection == .rosterNotCurrent else {
      return relayAdmissions.raisesAlert(rejection, of: encoded, current: roster)
    }
    guard relayAdmissions.refusalFollowsSignatures(rejection, of: encoded, current: roster) else {
      return false
    }
    guard let object else { return true }
    return !rosters.isCopyOfOlderRelayAdmission(object.header, head: roster)
  }

  private nonisolated func countRelayAdmissionRefusal(_ reason: String, source: RosterSource) {
    metrics.increment(
      MetricCatalog.relayAdmissionRejectionsTotal,
      labels: [LabelValue(RosterSourceLabel(source)), LabelValue(Reason(token: reason))])
  }

  /// Holds the stored record at start if it verifies again against `head`, the roster just loaded, as it did when
  /// it was kept, and its columns say what its bytes say. One naming another roster fails, as only a restore or
  /// tampering leaves one. Otherwise it is dropped, counted and raised, whatever it failed for.
  func loadRelayAdmission(under head: VerifiedRoster) throws(QueueRejection) {
    guard let stored = try read({ try $0.storedRelayAdmission() }) else { return }
    let reason: String
    do throws(RelayAdmissionRejection) {
      let record = try relayAdmissions.reverify(stored.object, current: head)
      // The bytes parsed as they verified, so only a defect leaves the expiry unread.
      if let expiresAt = try? SignedObject(parsing: stored.object).header.expiresAt,
        case let held = HeldRelayAdmission(record: record, expiresAt: expiresAt), stored.agrees(with: held)
      {
        relayAdmission = held
        return
      }
      reason = Self.storedColumnsDisagree
    } catch {
      reason = error.reason
    }
    try write { try $0.dropRelayAdmission() }
    countRelayAdmissionRefusal(reason, source: .load)
    alerts(.relayAdmissionRefused(reason: reason, source: .load))
  }

  /// The reason a stored record is dropped for when its columns say other than its bytes.
  static let storedColumnsDisagree = "stored_columns_disagree"

  /// At each sweep: the age of the record held, and `relay_admission_stale`, raised once each time the current roster
  /// names a relay and no unexpired record is held for it, and again only after one has been or the relay is gone.
  func sweepRelayAdmission(at now: Int64) {
    if let held = relayAdmission {
      metrics.set(
        MetricCatalog.relayAdmissionAgeSeconds, to: Double(max(0, now - held.record.issuedAt)))
    } else {
      metrics.clear(MetricCatalog.relayAdmissionAgeSeconds)
    }
    guard let roster = gate.roster.current?.roster, roster.document.relay != nil,
      relayAdmission.map({ now > SignedObjectHeader.lastFreshSecond(expiringAt: $0.expiresAt) }) ?? true
    else {
      relayAdmissionStaleRaised = false
      return
    }
    guard !relayAdmissionStaleRaised else { return }
    relayAdmissionStaleRaised = true
    alerts(
      .relayAdmissionStale(rosterVersion: roster.rosterVersion, heldExpiresAt: relayAdmission?.expiresAt))
  }
}

/// The relay admission row as stored.
struct StoredRelayAdmission {
  let rosterVersion: Int64
  let issuedAt: Int64
  let expiresAt: Int64
  let contentHash: Data
  let object: Data

  /// Whether every column says what the record's own bytes say.
  func agrees(with held: HeldRelayAdmission) -> Bool {
    rosterVersion == Int64(clamping: held.record.rosterVersion) && issuedAt == held.record.issuedAt
      && expiresAt == held.expiresAt && contentHash == held.record.contentHash
  }
}

extension Connection {
  func storedRelayAdmission() throws -> StoredRelayAdmission? {
    try row(
      "SELECT roster_version, issued_at, expires_at, content_hash, object FROM relay_admission WHERE slot = 1"
    ) { row in
      StoredRelayAdmission(
        rosterVersion: try row.integer(0), issuedAt: try row.integer(1), expiresAt: try row.integer(2),
        contentHash: try row.blob(3), object: try row.blob(4))
    }
  }

  /// Puts `held` in the one slot, in place of what it held.
  func keepRelayAdmission(_ held: HeldRelayAdmission, at now: Int64) throws {
    try run(
      """
      INSERT INTO relay_admission (slot, roster_version, issued_at, expires_at, content_hash, object, received_at)
      VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6)
      ON CONFLICT (slot) DO UPDATE SET roster_version = excluded.roster_version, issued_at = excluded.issued_at,
        expires_at = excluded.expires_at, content_hash = excluded.content_hash, object = excluded.object,
        received_at = excluded.received_at
      """, .integer(Int64(clamping: held.record.rosterVersion)), .integer(held.record.issuedAt),
      .integer(held.expiresAt), .blob(held.record.contentHash), .blob(held.record.encoded), .integer(now))
  }

  func dropRelayAdmission() throws {
    try run("DELETE FROM relay_admission WHERE slot = 1")
  }

  /// Drops the record held when it was issued after `time`, for the quarantine after a reset of the coordinator's
  /// clock; the issue time of the one dropped.
  func dropRelayAdmission(issuedAfter time: Int64) throws -> Int64? {
    guard let stored = try storedRelayAdmission(), stored.issuedAt > time else { return nil }
    try dropRelayAdmission()
    return stored.issuedAt
  }
}

import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation

/// The `relay-admission` record the coordinator holds (docs/spec/relay.md, "Admission"): the newest the vault signed
/// for the current roster, kept for the relay that roster names.
public struct HeldRelayAdmission: Equatable, Sendable {
  public let record: VerifiedRelayAdmission
  /// Unix seconds, from its header.
  public let expiresAt: Int64
  /// The last second its exact bytes, sent again, verify as a repeat under the roster it was held under: its expiry
  /// plus the clock tolerance, or its signers' expiry in that roster when sooner.
  let answerableThrough: Int64

  /// `record`, whose header is `header`, held under `roster`, the roster it was checked against.
  init(record: VerifiedRelayAdmission, header: SignedObjectHeader, under roster: VerifiedRoster) {
    self.record = record
    expiresAt = header.expiresAt
    let signers = [header.signer] + (header.presenceSigner.map { [$0] } ?? [])
    let signersExpireAt = signers.map { signer -> Int64 in
      guard case .rosterKey(let id) = signer else { return .max }
      // A signer the roster does not list is none whose bytes verify: never answered unverified.
      guard let identity = roster.document.identities.first(where: { $0.id == id }) else { return .min }
      return identity.expires ?? .max
    }
    answerableThrough = min(
      SignedObjectHeader.lastFreshSecond(expiringAt: expiresAt), signersExpireAt.min() ?? .max)
  }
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
  /// repeat of the one held, which changes nothing (docs/spec/relay.md, "Admission"). The exact bytes held are
  /// answered before any check, off the queue; any other bytes are verified off the queue, as a checkpoint is.
  /// Outside a session, `admission` bounds the check of its signatures, and its authority is charged as it is kept,
  /// which charges no identity's budget. A refusal after its signatures verified is raised, once per content hash,
  /// unless the record could be a copy of a genuine one.
  public nonisolated func publishRelayAdmission(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> RelayAdmissionPublication {
    guard let head = gate.roster.current else { throw .rosterUnavailable }
    let held = heldRelayAdmissionCopy.withLock { $0 }
    if let held, held.record.encoded == encoded, let repeated = exactRepeat(of: held, under: head) {
      return repeated
    }
    let checked = try verifying(.publishRelayAdmission, by: admission) { () throws(QueueRejection) in
      checkRelayAdmission(encoded, against: head, held: held?.record)
    }
    return try await hold(checked, encoded: encoded, checkedAgainst: head.roster, admission: admission)
  }

  /// The answer to the exact bytes of `held` sent again, without checking their signatures again, when they would
  /// verify as a repeat of it now under `trust`: of its roster, still the current one, since adopting any roster
  /// drops the record held; at an epoch not below the highest seen; and, by the coordinator's clock, issued no
  /// later than the tolerance ahead, and not past the second they are answerable through. Nil otherwise, and the
  /// bytes are checked as any record is.
  private nonisolated func exactRepeat(
    of held: HeldRelayAdmission, under trust: RosterHolder.Trust
  ) -> RelayAdmissionPublication? {
    let now = self.now
    // The roster version matters in one moment only: an adoption replaces the roster read here before it drops the
    // record held, so in between `held` can be the record of the roster before.
    guard let relay = trust.roster.document.relay, held.record.rosterVersion == trust.roster.rosterVersion,
      // Defence in depth, which cannot fail today: the highest epoch seen is the current roster's, loaded or adopted,
      // and the record held names that roster at its epoch.
      held.record.epoch >= trust.highestEpochSeen,
      held.record.issuedAt <= now + SignedObjectVerifier.clockTolerance, now <= held.answerableThrough
    else { return nil }
    return RelayAdmissionPublication(held: held, relayID: relay.id, kept: false)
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
  /// now the one held was kept meanwhile, a repeat; and a newer one is ordered again, against the row stored as read
  /// inside the transaction that records it and against the record in memory, so of two newer records checked at
  /// once, the second kept is kept only above the first, and is refused otherwise, its replay record rolled back.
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
          Self.refusal(repeated.order(againstHeld: relayAdmission?.record)), of: encoded, against: roster,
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
      let stored = try connection.storedRelayAdmissionKey()
      let record: VerifiedRelayAdmission
      do throws(RelayAdmissionRejection) {
        record = try relayAdmissions.commit(newer) { key, retainUntil, at in
          try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
        }
        // Ordered against the record held as read inside this transaction, and as held in memory, which only
        // this actor's turns change, each writing it before it ends: both must have it newer.
        let order = RelayAdmissionKey.order(of: record, against: stored)
        let held = record.order(againstHeld: relayAdmission?.record)
        if order != .newer || held != .newer { throw Self.refusal(order != .newer ? order : held) }
      } catch {
        throw refused(error, of: encoded, against: roster, source: .publish)
      }
      let held = HeldRelayAdmission(record: record, header: newer.object.header, under: roster)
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

  /// Why a record is refused when it stands in `order` against the record held, and that is not the order it was
  /// checked in, as the verifier refuses it.
  private static func refusal(_ order: RelayAdmissionOrder) -> RelayAdmissionRejection {
    switch order {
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
      // The bytes parsed as they verified, so only a defect leaves the header unread.
      if let header = try? SignedObject(parsing: stored.object).header,
        case let held = HeldRelayAdmission(record: record, header: header, under: head),
        stored.agrees(with: held)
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
  /// For the clock tolerance after a roster is adopted, a record not yet held is not stale: the vault signs one with
  /// every roster, and publishes it after the roster. A clock set back during the wait restarts it, from `now`.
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
    if relayAdmission == nil, let awaitedSince = relayAdmissionAwaitedSince {
      if now < awaitedSince { relayAdmissionAwaitedSince = now }
      if now - min(awaitedSince, now) <= SignedObjectVerifier.clockTolerance { return }
    }
    guard !relayAdmissionStaleRaised else { return }
    relayAdmissionStaleRaised = true
    alerts(
      .relayAdmissionStale(rosterVersion: roster.rosterVersion, heldExpiresAt: relayAdmission?.expiresAt))
  }
}

/// What orders the record held, as stored: its roster version, issue time and content hash.
struct RelayAdmissionKey {
  let rosterVersion: UInt64
  let issuedAt: Int64
  let contentHash: Data

  /// How `record` stands against the record of key `stored`, as ``VerifiedRelayAdmission/order(againstHeld:)``
  /// orders it: by roster version, then issue time, then content hash; newer than none.
  static func order(
    of record: VerifiedRelayAdmission, against stored: RelayAdmissionKey?
  ) -> RelayAdmissionOrder {
    guard let stored else { return .newer }
    let pair = (record.rosterVersion, record.issuedAt)
    let heldPair = (stored.rosterVersion, stored.issuedAt)
    if pair > heldPair { return .newer }
    if pair < heldPair { return .older }
    return record.contentHash == stored.contentHash ? .repeat : .conflict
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

  /// The order key of the record stored, read without its bytes.
  func storedRelayAdmissionKey() throws -> RelayAdmissionKey? {
    try row("SELECT roster_version, issued_at, content_hash FROM relay_admission WHERE slot = 1") { row in
      RelayAdmissionKey(
        rosterVersion: UInt64(clamping: try row.integer(0)), issuedAt: try row.integer(1),
        contentHash: try row.blob(2))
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

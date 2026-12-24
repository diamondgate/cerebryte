import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// The worker's prekeys (docs/spec/worker.md, "Prekeys"): made, published, rotated and deleted here. The private
/// halves never leave the node.
extension WorkerEngine {
  /// A new prekey is made once the current one is this old.
  static let prekeyRotationInterval: Int64 = 86_400
  /// A private prekey is deleted once more than this has passed since its expiry: the longest job-spec lifetime
  /// plus the clock tolerance at each end, so every spec that could have been sealed to it has expired everywhere,
  /// a spec taken until the end of its last second included.
  static let prekeyRetentionAfterExpiry: Int64 = JobObjects.maximumLifetimes[.jobSpec, default: 86_400] + 240
  /// No new prekey is made for an unknown id while the worker holds this many: rotation and epoch rises keep
  /// about three.
  static let maximumPrekeysForStrangers = 8
  /// The unknown ids remembered, so each is answered once.
  static let strangersRemembered = 64

  /// The prekey a box should be sealed to now: the newest held, leaving out one issued beyond the clock tolerance
  /// ahead of the worker's clock, as by a clock that ran ahead, which no submitter could seal to yet.
  var currentPrekey: WorkerPrekey? {
    let latest = currentTime + SignedObjectVerifier.clockTolerance
    return prekeys.values.filter { $0.issuedAt <= latest }.max { $0.isOlder(than: $1) }
  }

  /// The private key of the prekey `id`, while the worker holds it.
  func prekeyKey(_ id: UUID) -> PrekeyPrivateKey? { prekeys[id]?.key }

  /// The prekeys held, until the metrics endpoint exports `prekeys_held`.
  var prekeysHeld: Int { prekeys.count }

  /// Makes a new prekey when none is valid, the current one is 24 hours old, the roster raised the epoch, or the
  /// coordinator holds one of this node's that the worker does not (its state directory was put back from a copy),
  /// then publishes the current one when the coordinator holds another. Needs a roster to sign under, and a node
  /// the roster keeps in service. Makes none while the clock refuses new work: signed at raw time, ahead of guarded
  /// time while a step settles, it would not be current yet, and the next pass would make another.
  func maintainPrekeys() throws {
    guard let held = heldRoster, !standing.isOutOfService else { return }
    let now = currentTime
    let current = currentPrekey
    if clockRefusal == nil,
      current == nil || now >= current?.expiresAt ?? 0
        || now - (current?.issuedAt ?? now) >= Self.prekeyRotationInterval
        || (current?.epoch ?? 0) < held.highestEpochSeen || replacesStranger()
    {
      try makePrekey(under: held)
    }
    guard let current = currentPrekey, coordinatorPrekeyID != current.id, !publicationAwaitsClocks,
      refusedPublication != PrekeyRefusal(prekeyID: current.id, rosterHash: held.head.contentHash)
    else { return }
    schedulePublication()
  }

  /// Whether the prekey id the coordinator names, one the worker does not hold, is answered with a new prekey:
  /// once per id, at most once per the limits' `unknownPrekeyReplacementIntervalSeconds`, and while the worker holds fewer than
  /// ``maximumPrekeysForStrangers``. A coordinator naming unknown ids faster, by fault or on purpose, gets the
  /// current prekey published instead, and `prekey_churn` raised.
  private func replacesStranger() -> Bool {
    guard let id = coordinatorPrekeyID, prekeys[id] == nil, !strangersReplaced.contains(id) else {
      return false
    }
    let now = uptime.seconds
    if let last = strangerReplacedAt, now - last < environment.limits.unknownPrekeyReplacementIntervalSeconds
    {
      raisePrekeyChurn(id, reason: "rate_limited", at: now)
      return false
    }
    guard prekeys.count < Self.maximumPrekeysForStrangers else {
      raisePrekeyChurn(id, reason: "too_many_prekeys", at: now)
      return false
    }
    strangersReplaced = Array((strangersReplaced + [id]).suffix(Self.strangersRemembered))
    strangerReplacedAt = now
    environment.logger.warning(
      "unknown_prekey_named", metadata: ["coordinator_prekey_id": "\(id.lowercased)"])
    return true
  }

  private func raisePrekeyChurn(_ id: UUID, reason: String, at now: Int64) {
    if let raised = prekeyChurnRaisedAt,
      now - raised < environment.alertThresholds.prekeyChurnAlertIntervalSeconds
    {
      return
    }
    prekeyChurnRaisedAt = now
    environment.alerts(.prekeyChurn(coordinatorPrekeyID: id, reason: reason))
  }

  private func makePrekey(under held: HeldRoster) throws {
    let key = try PrekeyPrivateKey()
    let object = try requestSigner.signPrekey(for: key, under: held).encoded
    let prekey = try environment.prekeyFiles.store(
      key: key, object: object, nodeID: environment.identity.nodeID)
    prekeys[prekey.id] = prekey
    environment.logger.info(
      "prekey_created",
      metadata: [
        "prekey_id": "\(prekey.id.lowercased)", "expires_at": "\(prekey.expiresAt)",
        "epoch": "\(prekey.epoch)",
      ])
  }

  /// Notes the prekey a heartbeat reply says the coordinator holds for this node.
  func coordinatorHolds(_ id: UUID?) { coordinatorPrekeyID = id }

  func schedulePublication() {
    publicationRequested = true
    guard publicationTask == nil else { return }
    publicationTask = Task { await self.publishPending() }
  }

  private func publishPending() async {
    defer { publicationTask = nil }
    while publicationRequested, !Task.isCancelled {
      publicationRequested = false
      do {
        try await publishCurrentPrekey()
      } catch is CancellationError {
        return
      } catch {
        environment.logger.error("prekey_publication_failed", metadata: ["error": "\(error)"])
        return
      }
    }
  }

  /// Sends the current prekey until the coordinator answers it, through any outage, under the worker's back-off.
  /// A definitive refusal is logged, and that prekey is not sent again under the same roster.
  private func publishCurrentPrekey() async throws {
    var backoff = Backoff()
    while true {
      try Task.checkCancellation()
      guard let prekey = currentPrekey, coordinatorPrekeyID != prekey.id, let held = heldRoster else {
        return
      }
      switch await environment.transport.send(.publishPrekey(prekey.object)) {
      case .prekeyHeld(let id):
        publicationAccepted()
        coordinatorPrekeyID = id
        guard id == prekey.id else {
          // The coordinator kept a different prekey of this node's, one it takes as newer. The next heartbeat
          // treats it as the prekey the coordinator holds: one the worker does not hold goes by the unknown-id rule,
          // and one it holds but is not current yet has the current one sent again.
          environment.logger.warning(
            "prekey_publish_refused",
            metadata: [
              "prekey_id": "\(prekey.id.lowercased)", "reason": "newer_prekey_held",
              "held_prekey_id": "\(id.lowercased)",
            ])
          return
        }
        environment.logger.info(
          "prekey_published",
          metadata: ["prekey_id": "\(id.lowercased)", "expires_at": "\(prekey.expiresAt)"])
        // A coordinator that keeps forgetting the prekey must not grow the event log without bound.
        guard recordedPublication != id else { return }
        try environment.database.withConnection {
          try $0.appendEvent(at: currentTime, .prekeyPublished, reason: id.lowercased)
        }
        recordedPublication = id
        return
      case .refused(let problem) where problem.isRetryable:
        if problem.isRosterChanged { countResend(of: .prekey) }
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
      case .refused(let problem):
        // Refused for its time: sent again once the coordinator takes a request's time, rather than never under
        // this roster.
        if suspectPublicationClockSkew(problem) {
          publicationAwaitsClocks = true
        } else {
          refusedPublication = PrekeyRefusal(prekeyID: prekey.id, rosterHash: held.head.contentHash)
        }
        environment.logger.warning(
          "prekey_publish_refused",
          metadata: ["prekey_id": "\(prekey.id.lowercased)", "reason": "\(problem.reason)"])
        return
      case .unreachable, .notSent, .heldBack, .heartbeat, .offer, .noOffer, .accepted:
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
    }
  }

  /// Deletes each private prekey more than 86 640 s past its expiry, unless an attempt not yet ended was sealed to it: a
  /// restart must still be able to open that attempt's payload.
  func deleteLapsedPrekeys() throws {
    let now = currentTime
    let lapsed = prekeys.values.filter { now - $0.expiresAt > Self.prekeyRetentionAfterExpiry }
    guard !lapsed.isEmpty else { return }
    let sealedTo = try prekeysOfUnfinishedAttempts()
    for prekey in lapsed.sorted(by: { $0.isOlder(than: $1) }) where !sealedTo.contains(prekey.id) {
      try environment.prekeyFiles.delete(prekey.id)
      prekeys[prekey.id] = nil
      try environment.database.withConnection {
        try $0.appendEvent(at: now, .prekeyDeleted, reason: prekey.id.lowercased)
      }
      environment.logger.info(
        "prekey_deleted",
        metadata: ["prekey_id": "\(prekey.id.lowercased)", "expired_at": "\(prekey.expiresAt)"])
    }
  }

  /// Deletes every private prekey no attempt not yet ended was sealed to, after a clock reset (docs/spec/time.md,
  /// "Quarantine"): no box sealed to one before the reset opens here again.
  func deletePrekeysForQuarantine() throws {
    let now = currentTime
    let sealedTo = try prekeysOfUnfinishedAttempts()
    for prekey in prekeys.values.sorted(by: { $0.isOlder(than: $1) }) where !sealedTo.contains(prekey.id) {
      try environment.prekeyFiles.delete(prekey.id)
      prekeys[prekey.id] = nil
      // The new prekey made next answers the coordinator naming this one: it is no stranger to replace again.
      strangersReplaced = Array((strangersReplaced + [prekey.id]).suffix(Self.strangersRemembered))
      try environment.database.withConnection {
        try $0.appendEvent(at: now, .prekeyDeleted, reason: prekey.id.lowercased)
      }
      environment.logger.info(
        "prekey_deleted",
        metadata: [
          "prekey_id": "\(prekey.id.lowercased)", "expired_at": "\(prekey.expiresAt)", "cause": "clock_reset",
        ])
    }
  }

  /// The prekeys of this node that the payloads of attempts not yet ended were sealed to.
  private func prekeysOfUnfinishedAttempts() throws -> Set<UUID> {
    let node = environment.identity.nodeID
    let specs = try environment.database.withConnection { try $0.liveAttempts() }.map(\.spec)
    return Set(specs.compactMap { SealedPayload.prekeyID(in: $0, for: node) })
  }

  /// Raises `prekey_unpublished` once the coordinator has held no valid prekey of this node for the configured time, once
  /// per episode, unless the roster takes the node out of service or the coordinator refuses its heartbeats for its
  /// standing.
  func watchPrekeyPublication() {
    let now = currentTime
    // Whatever the worker's current prekey, the coordinator holds one of this node's that is valid.
    let published =
      coordinatorPrekeyID.flatMap { prekeys[$0] }.map {
        $0.issuedAt - SignedObjectVerifier.clockTolerance <= now && now < $0.expiresAt
      } ?? false
    guard !published else {
      unpublishedSince = nil
      unpublishedRaised = false
      return
    }
    let since = unpublishedSince ?? uptime.seconds
    unpublishedSince = since
    let unpublished = uptime.seconds - since
    // Out of service by the roster held, or by the coordinator's word, the node is expected to have none.
    guard unpublished >= environment.alertThresholds.prekeyUnpublishedAfterSeconds, !unpublishedRaised,
      !standing.isOutOfService,
      standingRefusal == nil
    else {
      return
    }
    unpublishedRaised = true
    environment.alerts(.prekeyUnpublished(unpublishedSeconds: unpublished))
  }
}

/// A prekey the coordinator refused definitively, and the roster it was refused under.
struct PrekeyRefusal: Equatable, Sendable {
  let prekeyID: UUID
  let rosterHash: Data
}

/// Reads a sealed job spec's box header without verifying anything: which prekey of a node it names.
enum SealedPayload {
  static func prekeyID(in spec: Data, for node: String) -> UUID? {
    guard let object = try? SignedObject(parsing: spec),
      let body = try? StrictJSONBody.decode(JobSpecBody.self, from: object.body),
      let box = try? body.sealedPayload()
    else { return nil }
    return box.recipients.first { $0.id == node }?.prekeyID
  }
}

extension UUID {
  /// As logs and the API write it.
  var lowercased: String { uuidString.lowercased() }
}

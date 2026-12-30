import CerebryteProtocol
import CerebryteStorage
import Foundation

/// A model request as the gateway's database holds it (`model_requests`, ``GatewayDatabase``): no content and no salt.
struct ModelRequestRow: Equatable, Sendable {
  let route: String
  /// ``SignedObject/contentHash`` of the object committed, which a repeat must match.
  let contentHash: Data
  /// The credit of the presence signature by the signer that came with it, as the start's evidence recorded it
  /// (``GrantEvaluator/recording(_:by:)``), read back; nil when none came.
  let presence: RecordedPresence?
  /// ``ModelRequestRows/running``, or the request's end.
  let state: String
  /// Once it ended, its reply's total byte count; nil when that was not recorded, or while it runs.
  let length: Int?
}

/// The rows of the model requests the gateway committed: each written in the transaction that records its object
/// against replay, ended once, and let go once it has ended for longer than `model_request_retention_seconds`.
enum ModelRequestRows {
  /// The state of a request that has not ended.
  static let running = "running"
  /// Ended rows let go at each commit, at most, so letting go never makes one start slow.
  static let pruneBatch: Int64 = 256

  /// In one transaction: `checked`'s reservation against its `max_cost`, its replay record, through `verifier`, which
  /// checked it, and its row, as `running` from `now` with `presence`'s key digest; and up to ``pruneBatch`` rows that ended
  /// before `prunedBefore` let go. A refusal records nothing, and so does a storage error, refused
  /// `replay_store_unavailable`.
  static func commit(
    _ checked: CheckedModelRequest, presence: RecordedPresence?, reservation: UInt64,
    by verifier: ModelRequestVerifier, signer: String, in database: Database, at now: Int64,
    prunedBefore: Int64
  ) throws(ModelRequestRejection) -> VerifiedModelRequest {
    do {
      return try database.withConnection { connection in
        try connection.transaction {
          try connection.run(
            """
            DELETE FROM model_requests WHERE (signer, unique_id) IN (
              SELECT signer, unique_id FROM model_requests WHERE ended_at < ?1 LIMIT ?2)
            """, .integer(prunedBefore), .integer(pruneBatch))
          let verified = try verifier.commit(checked, reservation: reservation) { key, retainUntil, at in
            try SQLiteReplayStore.insert(key, retainUntil: retainUntil, at: at, in: connection)
          }
          try connection.run(
            """
            INSERT INTO model_requests
              (signer, unique_id, content_hash, route, presence_key, reservation, state, started_at, ended_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, NULL)
            """, .text(signer), .blob(bytes(of: verified.object.header.uniqueID)),
            .blob(verified.object.contentHash), .text(verified.route),
            presence.map { .blob($0.keyDigest) } ?? .null, .integer(Int64(reservation)),
            .text(running), .integer(now))
          return verified
        }
      }
    } catch let rejection as ModelRequestRejection {
      throw rejection
    } catch {
      throw .object(.replayStoreUnavailable)
    }
  }

  /// The row of `signer`'s request `uniqueID`; nil when there is none.
  static func row(signer: String, uniqueID: UUID, in database: Database) throws -> ModelRequestRow? {
    try database.withConnection { connection in
      try connection.row(
        """
        SELECT route, content_hash, presence_key, state, reply_length FROM model_requests
        WHERE signer = ?1 AND unique_id = ?2
        """, [.text(signer), .blob(bytes(of: uniqueID))]
      ) { row in
        ModelRequestRow(
          route: try row.text(0), contentHash: try row.blob(1),
          presence: try row.optionalBlob(2).map(RecordedPresence.init(rehydratingFromRow:)),
          state: try row.text(3),
          length: try row.optionalInteger(4).map { Int($0) })
      }
    }
  }

  /// Records `end` for `signer`'s request `uniqueID` at `now`, with its reply's total byte count `length`; false when
  /// it had ended already, or has no row.
  static func end(
    signer: String, uniqueID: UUID, as end: ModelRequestEnd, length: Int, at now: Int64, in database: Database
  ) throws -> Bool {
    try database.withConnection { connection in
      try connection.run(
        """
        UPDATE model_requests SET state = ?3, ended_at = ?4, reply_length = ?5
        WHERE signer = ?1 AND unique_id = ?2 AND state = ?6
        """, .text(signer), .blob(bytes(of: uniqueID)), .text(end.rawValue), .integer(now),
        .integer(Int64(length)), .text(running))
      return connection.changes == 1
    }
  }

  /// Ends every request still running as `end` at `now`, as a start finds those its last run left, their length
  /// unknown, so null: how many.
  static func endRunning(as end: ModelRequestEnd, at now: Int64, in database: Database) throws -> Int {
    try database.withConnection { connection in
      try connection.run(
        "UPDATE model_requests SET state = ?1, ended_at = ?2 WHERE state = ?3", .text(end.rawValue),
        .integer(now), .text(running))
      return connection.changes
    }
  }

  /// The 16 bytes of `id` in RFC 9562 order, as the replay store keeps them.
  static func bytes(of id: UUID) -> Data { withUnsafeBytes(of: id.uuid) { Data($0) } }
}

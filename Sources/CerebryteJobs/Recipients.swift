import CerebryteProtocol
import Foundation

/// The nodes a job's payload is sealed to (docs/spec/sealed-box.md, "Recipients"), from a verified roster alone:
/// every active, unexpired `node` identity whose `node.jobs.run` grant covers the job's class and at least one of
/// its roster labels, and whose roster labels include every label the job asks for, as placement requires. Of
/// those, each with a valid prekey is a recipient and the rest are reported. Sealing refuses an empty list or more
/// than ``SealedBox/maximumRecipients``; nothing falls back to cleartext.
public struct RecipientSelection: Sendable {
  /// One per recipient node, the node's newest prekey, in ascending byte order of node id.
  public let prekeys: [VerifiedPrekey]
  /// Covered nodes with no valid prekey, in ascending byte order of id: the tool says so.
  public let withoutPrekey: [String]

  public var recipients: [SealRecipient] { prekeys.map(\.recipient) }

  /// - Parameter prekeys: as checked by a ``PrekeyVerifier`` for `roster`; one checked against any other roster,
  ///   or outside its validity at `now`, is not valid.
  public init(
    for schedule: ValidSchedule, in roster: VerifiedRoster, prekeys: [VerifiedPrekey], at now: Int64
  ) {
    let newest = Dictionary(
      prekeys.filter { $0.rosterContentHash == roster.contentHash && $0.isValid(at: now) }.map {
        ($0.node, $0)
      },
      uniquingKeysWith: { first, second in Self.newer(first, second) })
    let covered = Self.coveredNodes(for: schedule, in: roster, at: now)
    self.prekeys = covered.compactMap { newest[$0] }
    withoutPrekey = covered.filter { newest[$0] == nil }
  }

  private static func coveredNodes(for schedule: ValidSchedule, in roster: VerifiedRoster, at now: Int64)
    -> [String]
  {
    let grants = GrantEvaluator(roster: roster)
    let asked = Set(schedule.nodeLabels)
    return roster.document.identities
      .filter { identity in
        let labels = Set(identity.labels)
        // The evaluator refuses a subject that is not active or has expired (`subject_not_active`).
        return identity.kind == .node && asked.isSubset(of: labels)
          && grants.evaluate(
            .nodeJobsRun, by: identity.id,
            attributes: RequestAttributes(jobClass: schedule.jobClass, nodeLabels: labels), evidence: .none,
            at: now)
            == .allowed
      }
      .map(\.id)
      .sorted { Data($0.utf8).lexicographicallyPrecedes(Data($1.utf8)) }
  }

  /// The later issued; on a tie, the later expiring, then the greater id, then the greater bytes, which tell apart
  /// even a mirrored copy, so the choice never depends on the order prekeys arrive in.
  private static func newer(_ first: VerifiedPrekey, _ second: VerifiedPrekey) -> VerifiedPrekey {
    if first.issuedAt != second.issuedAt { return first.issuedAt > second.issuedAt ? first : second }
    if first.expiresAt != second.expiresAt { return first.expiresAt > second.expiresAt ? first : second }
    let firstID = withUnsafeBytes(of: first.prekeyID.uuid) { Data($0) }
    let secondID = withUnsafeBytes(of: second.prekeyID.uuid) { Data($0) }
    if firstID != secondID { return secondID.lexicographicallyPrecedes(firstID) ? first : second }
    return second.encoded.lexicographicallyPrecedes(first.encoded) ? first : second
  }
}

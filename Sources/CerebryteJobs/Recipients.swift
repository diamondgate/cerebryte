import CerebryteProtocol
import Foundation

/// The nodes a job's payload is sealed to (docs/spec/sealed-box.md, "Recipients"), from a verified roster alone:
/// every active, unexpired `node` identity whose `node.jobs.run` grant covers the job's class and at least one of
/// its roster labels, whose roster labels include every label the job asks for, and whose roster caps can hold the
/// job's resources, as placement requires. Of those, each with a valid prekey is a recipient. Covered nodes left
/// out are reported. Sealing refuses an empty list or more than ``SealedBox/maximumRecipients``; nothing falls back
/// to cleartext.
public struct RecipientSelection: Sendable {
  /// A node whose grant and labels cover the job but that is not a recipient, and why: the tool says so.
  public struct LeftOut: Equatable, Sendable {
    public enum Reason: String, Sendable {
      /// Its roster caps can never hold the job's resources, so placement would never offer it the job.
      case capsTooSmall = "caps_too_small"
      case noValidPrekey = "no_valid_prekey"
    }

    public let node: String
    public let reason: Reason

    public init(node: String, reason: Reason) {
      self.node = node
      self.reason = reason
    }
  }

  /// One per recipient node, the node's newest prekey, in ascending byte order of node id.
  public let prekeys: [VerifiedPrekey]
  /// In ascending byte order of node id. A node whose caps are too small is reported so whether or not it has a
  /// prekey.
  public let leftOut: [LeftOut]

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
    var chosen: [VerifiedPrekey] = []
    var leftOut: [LeftOut] = []
    for identity in Self.coveredNodes(for: schedule, in: roster, at: now) {
      // The fit rule placement applies to the node's roster caps, shared with the queue.
      guard let caps = identity.capacityCaps, let ceiling = Capacity.ceiling(of: caps),
        schedule.resources.fit(in: ceiling.resources)
      else {
        leftOut.append(LeftOut(node: identity.id, reason: .capsTooSmall))
        continue
      }
      if let prekey = newest[identity.id] {
        chosen.append(prekey)
      } else {
        leftOut.append(LeftOut(node: identity.id, reason: .noValidPrekey))
      }
    }
    self.prekeys = chosen
    self.leftOut = leftOut
  }

  /// Nodes whose grant and labels cover the job, in ascending byte order of id.
  private static func coveredNodes(for schedule: ValidSchedule, in roster: VerifiedRoster, at now: Int64)
    -> [RosterIdentity]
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
      .sorted { Data($0.id.utf8).lexicographicallyPrecedes(Data($1.id.utf8)) }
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

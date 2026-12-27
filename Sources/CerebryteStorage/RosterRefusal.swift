import CerebryteProtocol
import Foundation

/// Who could have made a refused roster or checkpoint, which decides how it is reported (docs/operations.md,
/// "Observability"). Every node that receives rosters reports refusals the same way.
public struct RosterRefusalAssessment: Equatable, Sendable {
  /// A copy of a genuine object, which anyone holding one can send: only logged and counted.
  public let isCopy: Bool
  /// Refused after its signatures verified, so a key the roster names made it.
  public let followsSignatures: Bool
  /// Two rosters share a version: raised every time, whatever else is.
  public let fork: RosterFork?

  /// Raised as an alert, once per object: refused after its signatures verified, and not a copy.
  public var raisesAlert: Bool { followsSignatures && !isCopy }
}

/// A roster or checkpoint with valid signatures naming a different roster at a version held here.
public struct RosterFork: Equatable, Sendable {
  public let version: UInt64
  public let held: Data
  /// The other roster's content hash; nil for a roster refused as not chaining onto the held one that names no
  /// roster before it.
  public let published: Data?
}

/// Where a refused roster puts itself in the chain, read without the rest of its body, which a roster for a newer
/// engine may write in ways this one cannot decode.
package struct ClaimedPlace: Decodable {
  let fleetID: UUID
  package let version: UInt64
  let previousHash: Data?
  package let epoch: UInt64

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case version
    case previousHash = "previous_hash"
    case epoch
  }

  /// The place a roster's `body` claims; nil when it claims none this engine can read.
  package init?(body: Data) {
    guard let place = try? JSONDecoder().decode(Self.self, from: body) else { return nil }
    self = place
  }
}

extension RosterStore {
  /// How a roster refused by ``check(_:after:)`` is reported. A roster is a copy when a roster with its content
  /// hash is stored.
  public func assess(
    _ rejection: RosterRejection, of encoded: Data, after head: VerifiedRoster?
  ) -> RosterRefusalAssessment {
    let followsSignatures = refusalFollowsSignatures(rejection, of: encoded, after: head)
    let object = try? SignedObject(parsing: encoded)
    let isCopy =
      object.map { object in
        (try? read { try Self.storesRoster(contentHash: object.contentHash, in: $0) }) ?? false
      } ?? false
    guard !isCopy, let head,
      let header = object?.header,
      let claimed = object.flatMap({ ClaimedPlace(body: $0.body) })
    else { return RosterRefusalAssessment(isCopy: isCopy, followsSignatures: followsSignatures, fork: nil) }
    return RosterRefusalAssessment(
      isCopy: false, followsSignatures: followsSignatures,
      fork: fork(rejection, claimed: claimed, header: header, encoded: encoded, head: head))
  }

  /// How a checkpoint refused by ``checkCheckpoint(_:of:)`` is reported.
  public func assess(
    _ rejection: RosterCheckpointRejection, of encoded: Data, checkpointOf head: VerifiedRoster
  ) -> RosterRefusalAssessment {
    let followsSignatures = refusalFollowsSignatures(rejection, of: encoded, checkpointOf: head)
    let object = try? SignedObject(parsing: encoded)
    let named = object.flatMap { try? StrictJSONBody.decode(CheckpointBody.self, from: $0.body).rosterHash }
    guard let object, let named else {
      return RosterRefusalAssessment(isCopy: false, followsSignatures: followsSignatures, fork: nil)
    }
    if isCopy(rejection, checkpoint: object.header, naming: named, head: head) {
      return RosterRefusalAssessment(isCopy: true, followsSignatures: followsSignatures, fork: nil)
    }
    return RosterRefusalAssessment(
      isCopy: false, followsSignatures: followsSignatures,
      fork: fork(rejection, checkpoint: object.header, naming: named, head: head))
  }

  /// A fork: a roster whose signatures verified, naming another roster at a version held here. Every reason
  /// here comes after the signature checks.
  private func fork(
    _ rejection: RosterRejection, claimed: ClaimedPlace, header: SignedObjectHeader, encoded: Data,
    head: VerifiedRoster
  ) -> RosterFork? {
    switch rejection {
    case .chainBroken:
      return RosterFork(version: head.rosterVersion, held: head.contentHash, published: claimed.previousHash)
    case .versionNotIncreasing:
      return heldElsewhere(claimed.version, encoded)
    case .engineTooOld, .invalidEngineVersion:
      // Both reported before the chain is checked, so what would have shown a fork under the two reasons above,
      // and the checks that come before them, are made here.
      let limit = UInt64(RosterVerifier.maximumInteger)
      guard claimed.version <= limit, claimed.epoch <= limit, claimed.fleetID == header.fleetID,
        claimed.epoch == header.epoch, claimed.epoch >= head.document.epoch
      else { return nil }
      if claimed.version <= head.rosterVersion { return heldElsewhere(claimed.version, encoded) }
      guard claimed.previousHash != head.contentHash else { return nil }
      return RosterFork(version: head.rosterVersion, held: head.contentHash, published: claimed.previousHash)
    case .notBasedOnCurrentRoster, .object(.replayed):
      // Both come before the signers are checked: any identity of the roster can sign such an object. Not a
      // copy, a replay reuses a genuine object's unique id.
      guard let header = try? SignedObject(parsing: encoded).header,
        Self.isSignedByRosterSigners(header, of: head)
      else { return nil }
      return heldElsewhere(claimed.version, encoded)
    default:
      return nil
    }
  }

  /// A fork when the version is held under another content hash than `encoded`'s.
  private func heldElsewhere(_ version: UInt64, _ encoded: Data) -> RosterFork? {
    guard let published = try? SignedObject(parsing: encoded).contentHash,
      let held = try? read({ try Self.contentHash(ofVersion: version, in: $0) }),
      held != published
    else { return nil }
    return RosterFork(version: version, held: held, published: published)
  }

  /// Whether `header` names signers who may sign a roster under `roster`: one of its vault nodes with one of
  /// its consoles under production trust, or the development key alone under development trust. Their
  /// signatures are already verified.
  private static func isSignedByRosterSigners(_ header: SignedObjectHeader, of roster: VerifiedRoster) -> Bool
  {
    switch (header.signer, header.presenceSigner) {
    case (.developmentKey, nil):
      return roster.acceptedUnderDevelopmentKey
    case (.rosterKey(let vaultNode), .rosterKey(let console)?):
      return !roster.acceptedUnderDevelopmentKey && roster.document.vaultNodes.contains(vaultNode)
        && roster.document.identities.contains { $0.id == console && $0.kind == .console }
    default:
      return false
    }
  }

  /// Whether a refused checkpoint is a copy of a genuine one, which anyone holding it can send: refused only as
  /// a copy can be, signed as genuine checkpoints of the roster it names are (by one of that roster's vault
  /// nodes, or the development key under development trust), naming a stored roster at the version and epoch
  /// it claims and, when refused for being old, issued before the next roster was (a vault node signs a
  /// checkpoint with every roster). Only the newest checkpoint is stored, so its own content hash would not
  /// recognize copies of older ones.
  private func isCopy(
    _ rejection: RosterCheckpointRejection, checkpoint header: SignedObjectHeader, naming rosterHash: Data,
    head: VerifiedRoster
  ) -> Bool {
    let old = rejection == .rosterNotCurrent || rejection == .object(.staleEpoch)
    guard old || rejection == .object(.replayed) || rejection == .object(.expired),
      header.presenceSigner == nil,
      let named = try? read({ try Self.checkpointFacts(ofVersion: header.rosterVersion, in: $0) }),
      named.contentHash == rosterHash, named.epoch == header.epoch
    else { return false }
    switch header.signer {
    case .developmentKey where head.acceptedUnderDevelopmentKey: break
    case .rosterKey(let vaultNode)
    where !head.acceptedUnderDevelopmentKey && named.vaultNodes.contains(vaultNode):
      break
    default: return false
    }
    guard old else { return true }
    guard let successor = named.successorIssuedAt else { return false }
    return header.issuedAt
      <= successor.addingReportingOverflow(SignedObjectVerifier.clockTolerance).partialValue
  }

  /// Whether a relay admission record refused as naming an older roster than `head` could be a copy of a genuine
  /// one, which anyone holding one can send: signed alone, as genuine records of the roster it names are, by one of
  /// that roster's vault nodes (the development key under development trust), naming a stored roster at the epoch
  /// it claims, and issued no later than the clock tolerance after the next roster was, since the vault signs a
  /// record with every roster. A fresh one from a vault node the next roster no longer trusts is no copy.
  public func isCopyOfOlderRelayAdmission(_ header: SignedObjectHeader, head: VerifiedRoster) -> Bool {
    guard header.rosterVersion < head.rosterVersion, header.presenceSigner == nil,
      let named = try? read({ try Self.checkpointFacts(ofVersion: header.rosterVersion, in: $0) }),
      named.epoch == header.epoch, let successor = named.successorIssuedAt
    else { return false }
    switch header.signer {
    case .developmentKey where head.acceptedUnderDevelopmentKey: break
    case .rosterKey(let vaultNode)
    where !head.acceptedUnderDevelopmentKey && named.vaultNodes.contains(vaultNode):
      break
    default: return false
    }
    return header.issuedAt
      <= successor.addingReportingOverflow(SignedObjectVerifier.clockTolerance).partialValue
  }

  /// A fork: a checkpoint by a vault node of `head` (the development key under development trust) naming
  /// another roster at a version held here. A mismatch comes after the signer check; a replay, which reuses a
  /// genuine checkpoint's unique id, before it.
  private func fork(
    _ rejection: RosterCheckpointRejection, checkpoint header: SignedObjectHeader, naming rosterHash: Data,
    head: VerifiedRoster
  ) -> RosterFork? {
    guard rejection == .rosterMismatch || rejection == .object(.replayed) else { return nil }
    switch header.signer {
    case .developmentKey where head.acceptedUnderDevelopmentKey: break
    case .rosterKey(let vaultNode)
    where !head.acceptedUnderDevelopmentKey && head.document.vaultNodes.contains(vaultNode):
      break
    default: return nil
    }
    guard let held = try? read({ try Self.contentHash(ofVersion: header.rosterVersion, in: $0) }),
      held != rosterHash
    else { return nil }
    return RosterFork(version: header.rosterVersion, held: held, published: rosterHash)
  }
}

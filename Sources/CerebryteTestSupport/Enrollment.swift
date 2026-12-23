import CerebryteEnrollment
import CerebryteProtocol
import Foundation

/// The fleet's enrollment authority and the messages it routes, with throwaway keys: the authority's, its prekey,
/// and each device's.
public struct EnrollmentScene: Sendable {
  public let fleet: Fleet
  public let authority: EnrollmentAuthority
  public let prekey: PrekeyPrivateKey
  /// The authority's signed `enrollment-prekey` for ``prekey``.
  public let prekeyObject: Data

  public init(fleet: Fleet) throws {
    self.fleet = fleet
    authority = try EnrollmentAuthority(
      trust: fleet.fleetTrust, signer: fleet.enrollmentSigner, clock: fleet.clock)
    prekey = try PrekeyPrivateKey()
    prekeyObject = try authority.publishPrekey(prekey, current: fleet.roster)
  }

  /// The authority's identity public key, as a device is served it.
  public var authorityKey: CompositePublicKey {
    fleet.trust == .production ? fleet.key(Fleet.vault).publicKey : fleet.developmentKey.publicKey
  }

  /// A grant for a new node, `id`, as the worker role.
  public static func nodeGrant(id: String = "mac-10", supersedes: String? = nil) -> EnrollmentGrant {
    EnrollmentGrant(
      kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: ["macos"],
      bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)], capacityCaps: Fleet.defaultCaps,
      supersedes: supersedes)
  }

  /// A grant for the coordinator's own identity, `id`: a node in the coordinator role.
  public static func coordinatorGrant(id: String = "coordinator-1") -> EnrollmentGrant {
    EnrollmentGrant(
      kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: [],
      bindings: [RoleBinding(role: "coordinator", scope: nil, expires: nil)], capacityCaps: Fleet.defaultCaps,
      supersedes: nil)
  }

  /// A token issued under the fleet's genesis roster, and its signed announcement.
  public func issue(_ grant: EnrollmentGrant = nodeGrant()) throws -> (
    bundle: EnrollmentBundle, announcement: Data
  ) {
    let bundle = try authority.issue(grant, addressHint: "127.0.0.1:23732", chain: [fleet.roster])
    return (bundle, try authority.announce(bundle.token.id, current: fleet.roster))
  }

  /// A device's request under `bundle`, with new throwaway keys, prepared after checking the authority's prekey.
  public func device(
    _ bundle: EnrollmentBundle, id: String = "mac-10"
  ) throws -> (pending: PendingEnrollment, replyKey: PrekeyPrivateKey) {
    let replyKey = try PrekeyPrivateKey()
    let verified = try AuthorityPrekey.check(
      prekeyObject, authorityKey: authorityKey.rawRepresentation, bundle: bundle, clock: fleet.clock)
    let pending = try PendingEnrollment(
      bundle: bundle, authority: verified, kind: .node, id: id,
      identityKey: EnrollmentKey(
        signer: try SoftwareCompositeSigningKey(),
        protection: KeyProtection(mldsa: .software, ecdsa: .software)),
      replyKey: replyKey, confirmation: .remote)
    return (pending, replyKey)
  }

  /// The authority's response to `pending`, approved as its token granted, with the roster that adds it.
  public func approve(
    _ pending: PendingEnrollment, grant: EnrollmentGrant = nodeGrant()
  ) throws -> EnrollmentApproval {
    _ = try authority.receive(pending.envelope.encoded, chain: [fleet.roster])
    return try authority.approve(
      pending.requestID, typedWords: pending.fingerprint.typedWords.joined(separator: " "), grant: grant,
      chain: [fleet.roster])
  }
}

extension Fleet {
  /// The signer the fleet's enrollment authority holds: the vault node with its console in production, the
  /// development key otherwise.
  public var enrollmentSigner: EnrollmentSigner {
    trust == .production
      ? .vaultNode(
        Self.vault, identityKey: key(Self.vault), console: Self.console,
        consolePresenceKey: consolePresenceKey)
      : .development(developmentKey)
  }
}

/// `encoded`, an enrollment envelope, naming `tokenID` or `requestID` in place of its own. The coordinator opens no
/// envelope, so anyone can send one naming whatever ids they like, with no key at all.
public func enrollmentEnvelope(_ encoded: Data, naming tokenID: UUID? = nil, request requestID: UUID? = nil)
  -> Data
{
  var renamed = encoded
  // A version (2 bytes), then the token id and the request id, 16 bytes each (docs/spec/enrollment.md, "Request").
  if let tokenID { renamed.replaceSubrange(2..<18, with: withUnsafeBytes(of: tokenID.uuid) { Data($0) }) }
  if let requestID {
    renamed.replaceSubrange(18..<34, with: withUnsafeBytes(of: requestID.uuid) { Data($0) })
  }
  return renamed
}

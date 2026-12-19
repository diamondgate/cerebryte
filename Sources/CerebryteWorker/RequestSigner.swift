import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Signs the worker's requests as its node: under the roster version and epoch it holds, version 0 and epoch 0
/// before it holds any, so a reply or an authenticated refusal carries the chain from version 1.
struct RequestSigner: Sendable {
  let identity: NodeIdentity
  let fleetID: UUID
  let clock: any WallClock

  /// How long each request stays valid: long enough to ride out a short outage resending the same bytes.
  static func lifetime(of type: ObjectType) -> Int64 { type == .attemptResult ? 600 : 120 }

  func sign(_ type: ObjectType, body: some Encodable, under held: HeldRoster?) throws -> SignedRequest {
    try sign(
      type, body: body, under: held, lifetime: Self.lifetime(of: type),
      audience: JobObjects.audience(for: type))
  }

  /// Signs under `rosterVersion` and `epoch` rather than a roster held: an enrolling node's directory requests,
  /// before it has verified the rosters it is catching up.
  func sign(
    _ type: ObjectType, body: some Encodable, rosterVersion: UInt64, epoch: UInt64
  ) throws -> SignedRequest {
    try sign(
      type, body: body, rosterVersion: rosterVersion, epoch: epoch, lifetime: Self.lifetime(of: type),
      audience: JobObjects.audience(for: type))
  }

  /// The node's signed `prekey` for `key`: for every member of the fleet, valid as long as a prekey may be.
  func signPrekey(for key: PrekeyPrivateKey, under held: HeldRoster) throws -> SignedRequest {
    try sign(
      .prekey, body: PrekeyBody(publicKey: key.publicKeyRepresentation), under: held,
      lifetime: PrekeyVerifier.maximumLifetime, audience: RosterVerifier.audience)
  }

  private func sign(
    _ type: ObjectType, body: some Encodable, under held: HeldRoster?, lifetime: Int64, audience: String
  ) throws -> SignedRequest {
    try sign(
      type, body: body, rosterVersion: held?.head.rosterVersion ?? 0, epoch: held?.highestEpochSeen ?? 0,
      lifetime: lifetime, audience: audience)
  }

  private func sign(
    _ type: ObjectType, body: some Encodable, rosterVersion: UInt64, epoch: UInt64, lifetime: Int64,
    audience: String
  ) throws -> SignedRequest {
    let issuedAt = wholeSeconds(clock.now())
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch, rosterVersion: rosterVersion, signer: .rosterKey(identity.nodeID), audience: audience)
    let object = try SignedObject.sign(
      header: header, body: try JSONEncoder().encode(body),
      signers: [.identity(.rosterKey(identity.nodeID), identity.signingKey)])
    return SignedRequest(encoded: object.encoded, expiresAt: header.expiresAt)
  }
}

/// A signed request and when it stops being valid.
struct SignedRequest: Equatable, Sendable {
  let encoded: Data
  let expiresAt: Int64
}

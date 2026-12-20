import CerebryteProtocol
import Foundation

/// Signs as one roster identity, with its identity key alone, under the roster version and epoch given: the header
/// every request a device signs shares.
package struct RosterKeySigner: Sendable {
  package let id: String
  package let key: any CompositeSigningKey
  package let fleetID: UUID
  package let clock: any WallClock

  package init(id: String, key: any CompositeSigningKey, fleetID: UUID, clock: any WallClock) {
    self.id = id
    self.key = key
    self.fleetID = fleetID
    self.clock = clock
  }

  package func sign(
    _ type: ObjectType, body: some Encodable, rosterVersion: UInt64, epoch: UInt64, lifetime: Int64,
    audience: String
  ) throws -> SignedObject {
    let issuedAt = wholeSeconds(clock.now())
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch, rosterVersion: rosterVersion, signer: .rosterKey(id), audience: audience)
    return try SignedObject.sign(
      header: header, body: try JSONEncoder().encode(body), signers: [.identity(.rosterKey(id), key)])
  }
}

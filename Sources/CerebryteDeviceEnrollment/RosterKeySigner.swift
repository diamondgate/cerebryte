import CerebryteProtocol
import Foundation

/// Signs as one roster identity, with its identity key alone, under the roster version and epoch given: the header
/// every request a device signs shares.
package struct RosterKeySigner: Sendable {
  package let id: String
  package let key: any CompositeSigningKey
  package let fleetID: UUID
  package let clock: any SigningClock

  package init(id: String, key: any CompositeSigningKey, fleetID: UUID, clock: any SigningClock) {
    self.id = id
    self.key = key
    self.fleetID = fleetID
    self.clock = clock
  }

  /// - Parameter uniqueID: the header's, new unless given, as a job spec's is: its payload is sealed to it first.
  package func sign(
    _ type: ObjectType, body: some Encodable, rosterVersion: UInt64, epoch: UInt64, lifetime: Int64,
    audience: String, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> SignedObject {
    try sign(
      type, at: SigningInstant(clock), body: body, rosterVersion: rosterVersion, epoch: epoch,
      lifetime: lifetime,
      audience: audience, uniqueID: uniqueID)
  }

  /// Signs at `instant`, a reading of a signing clock its body was made from, so the two agree.
  package func sign(
    _ type: ObjectType, at instant: SigningInstant, body: some Encodable, rosterVersion: UInt64,
    epoch: UInt64,
    lifetime: Int64, audience: String, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> SignedObject {
    let issuedAt = wholeSeconds(instant.date)
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: uniqueID, issuedAt: issuedAt, expiresAt: issuedAt + lifetime,
      epoch: epoch, rosterVersion: rosterVersion, signer: .rosterKey(id), audience: audience)
    return try SignedObject.sign(
      header: header, body: try JSONEncoder().encode(body), signers: [.identity(.rosterKey(id), key)])
  }
}

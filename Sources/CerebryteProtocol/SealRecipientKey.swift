import Crypto
import Foundation

extension SealRecipient {
  /// A recipient from an X-Wing public key the enrolment checks vouch for (docs/spec/enrollment.md): the
  /// authority's `enrollment-prekey`, pinned by the bundle, or a device's reply key, covered by its proofs. Nil
  /// unless the key passes the checks ``PrekeyVerifier`` applies to a prekey: 1216 bytes that re-encode to the
  /// same bytes, and that HPKE will encapsulate to.
  package init?(id: String, prekeyID: UUID, publicKey raw: Data) {
    guard raw.count == PrekeyPrivateKey.publicKeyCount,
      let publicKey = try? XWingMLKEM768X25519.PublicKey(rawRepresentation: raw),
      publicKey.rawRepresentation == raw, SealedBox.canSeal(to: publicKey)
    else { return nil }
    self.init(id: id, prekeyID: prekeyID, publicKey: publicKey)
  }
}

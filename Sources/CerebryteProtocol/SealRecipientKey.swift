import Crypto
import Foundation

extension SealRecipient {
  /// A recipient from an X-Wing public key that this package's own checks vouch for: a prekey checked against a
  /// roster (``PrekeyVerifier``), or a key the enrolment checks pin (docs/spec/enrollment.md). Nil unless the key
  /// is 1216 bytes, re-encodes to the same bytes, and HPKE will encapsulate to it.
  package init?(id: String, prekeyID: UUID, publicKey raw: Data) {
    guard raw.count == PrekeyPrivateKey.publicKeyCount,
      let publicKey = try? XWingMLKEM768X25519.PublicKey(rawRepresentation: raw),
      publicKey.rawRepresentation == raw, SealedBox.canSeal(to: publicKey)
    else { return nil }
    self.init(id: id, prekeyID: prekeyID, publicKey: publicKey)
  }
}

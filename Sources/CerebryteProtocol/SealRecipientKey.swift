import Foundation

extension SealRecipient {
  /// A recipient from an X-Wing public key the enrollment checks vouch for (docs/spec/enrollment.md): the
  /// authority's `enrollment-prekey`, pinned by the bundle, or a device's reply key, covered by its proofs. Nil
  /// unless the key passes the check a node's prekey gets, ``PrekeyBody/sealablePublicKey()``.
  package init?(id: String, prekeyID: UUID, publicKey raw: Data) {
    guard let publicKey = try? PrekeyBody(publicKey: raw).sealablePublicKey() else { return nil }
    self.init(id: id, prekeyID: prekeyID, publicKey: publicKey)
  }
}

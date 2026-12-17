import CerebryteProtocol
import Crypto
import Foundation

/// The same object with its ECDSA half replaced by the mirror (r, n − s): still valid, different bytes
/// (docs/protocol.md, "Design note: signature malleability").
public func mirrored(_ encoded: Data) throws -> Data {
  let object = try SignedObject(parsing: encoded)
  let slots = try object.signatures.map { slot in
    SignatureSlot(
      signer: slot.signer, role: slot.role,
      signature: slot.signature.prefix(mldsaSignatureCount)
        + (try mirrorS(of: slot.signature.dropFirst(mldsaSignatureCount))))
  }
  return frame(object, signatures: slots)
}

/// `first` with its signature slot at `index` taken from `second`, a copy of the same object with other valid
/// signatures: still valid, different bytes.
public func recombined(_ first: Data, _ second: Data, slot index: Int) throws -> Data {
  let object = try SignedObject(parsing: first)
  var slots = object.signatures
  slots[index] = try SignedObject(parsing: second).signatures[index]
  return frame(object, signatures: slots)
}

/// ML-DSA-65 signatures are 3309 bytes (RFC 10073 §4.3); the DER ECDSA half follows.
private let mldsaSignatureCount = 3309

/// secp256r1 group order n (SEC 2 §2.4.2).
private let p256Order: [UInt8] = [
  0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
  0xBC, 0xE6, 0xFA, 0xAD, 0xA7, 0x17, 0x9E, 0x84, 0xF3, 0xB9, 0xCA, 0xC2, 0xFC, 0x63, 0x25, 0x51,
]

private func mirrorS(of der: Data) throws -> Data {
  let raw = try P256.Signing.ECDSASignature(derRepresentation: der).rawRepresentation
  var s = [UInt8](repeating: 0, count: 32)
  var borrow = 0
  for (index, byte) in zip(p256Order.indices, raw.suffix(32)).reversed() {
    let difference = Int(p256Order[index]) - Int(byte) - borrow
    s[index] = UInt8(truncatingIfNeeded: difference)
    borrow = difference < 0 ? 1 : 0
  }
  return try P256.Signing.ECDSASignature(rawRepresentation: raw.prefix(32) + s).derRepresentation
}

/// The signed-object framing of docs/spec/signed-object.md, written out independently of the encoder.
private func frame(_ object: SignedObject, signatures: [SignatureSlot]) -> Data {
  var bytes = Data()
  func appendLength(_ count: Int) { bytes += withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) } }
  appendLength(object.encodedHeader.count)
  bytes += object.encodedHeader + object.bodyDigest
  appendLength(object.salt.count + object.body.count)
  bytes += object.salt + object.body
  bytes.append(UInt8(signatures.count))
  for slot in signatures {
    bytes += slot.signer.wireEncoding
    bytes.append(slot.role.rawValue)
    appendLength(slot.signature.count)
    bytes += slot.signature
  }
  return bytes
}

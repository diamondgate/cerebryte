import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// A wall clock the test moves by hand; nothing in the suite sleeps.
final class ManualClock: VerifyingClock, SigningClock {
  private let seconds: Mutex<TimeInterval>

  init(_ seconds: Int64) { self.seconds = Mutex(TimeInterval(seconds)) }

  func now() -> Date { Date(timeIntervalSince1970: seconds.withLock { $0 }) }

  func set(_ value: TimeInterval) { seconds.withLock { $0 = value } }
}

/// A clock that moves forward `step` seconds after every read, and counts its reads, for tests that pin how often a
/// verifier reads it.
final class SteppingClock: VerifyingClock {
  private let state: Mutex<(seconds: Int64, reads: Int)>
  private let step: Int64

  init(start: Int64, step: Int64) {
    state = Mutex((start, 0))
    self.step = step
  }

  var reads: Int { state.withLock { $0.reads } }

  func now() -> Date {
    state.withLock { state in
      defer { state = (state.seconds + step, state.reads + 1) }
      return Date(timeIntervalSince1970: TimeInterval(state.seconds))
    }
  }
}

/// A fixed signer directory, standing in for a roster.
struct TestDirectory: SignerDirectory {
  var rosterVersion: UInt64
  var rosterContentHash = Fixture.rosterContentHash
  var entries: [SignerReference: DirectoryEntry]
  var acceptedUnderDevelopmentKey = false

  func entry(for reference: SignerReference) -> DirectoryEntry? { entries[reference] }
}

enum Fixture {
  static let now: Int64 = 1_800_000_000
  static let fleet = UUID(
    uuid: (0x6F, 0x1D, 0x3C, 0x1E, 0x9A, 0x4B, 0x4C, 0x55, 0x8E, 0x2A, 0x3B, 0x7D, 0x9F, 0x0A, 0x1C, 0x24))
  static let otherFleet = UUID(
    uuid: (0x0B, 0x9E, 0x7A, 0x61, 0x2C, 0x3D, 0x4E, 0x5F, 0x8A, 0x9B, 0x0C, 0x1D, 0x2E, 0x3F, 0x4A, 0x5B))
  static let audience = "worker-1"
  /// The content hash test directories and evaluation-only rosters stand for.
  static let rosterContentHash = Data(repeating: 0x11, count: 32)
  static let objectType = "job-spec"
  static let body = Data(#"{"job":"build","class":"ci"}"#.utf8)

  static func header(
    signer: SignerReference = .rosterKey("alice"),
    presenceSigner: SignerReference? = nil,
    type: String = objectType,
    version: ProtocolVersion = .current,
    suite: SignatureSuite = .compositeMLDSA65ECDSAP256,
    fleet: UUID = fleet,
    issuedAt: Int64 = now,
    expiresAt: Int64 = now + 3600,
    epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1,
    audience: String = audience
  ) throws -> SignedObjectHeader {
    SignedObjectHeader(
      protocolVersion: version, suite: suite, objectType: try ObjectType(type), fleetID: fleet,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issuedAt, expiresAt: expiresAt, epoch: epoch,
      rosterVersion: rosterVersion, signer: signer, presenceSigner: presenceSigner, audience: audience)
  }

  static func policy(minimumSuite: SignatureSuite = .compositeMLDSA65ECDSAP256) -> VerifierPolicy {
    VerifierPolicy(fleetID: fleet, audiences: [audience], minimumSuite: minimumSuite)
  }
}

/// Re-frames an object with a different protected header or signature slots, written independently of the
/// encoder from docs/spec/signed-object.md so the tests also check the layout.
func reframe(_ object: SignedObject, header: Data? = nil, signatures: [SignatureSlot]) -> Data {
  let header = header ?? object.encodedHeader
  var bytes = Data()
  appendLength(header.count, to: &bytes)
  bytes += header + object.bodyDigest
  appendLength(object.salt.count + object.body.count, to: &bytes)
  bytes += object.salt + object.body
  bytes.append(UInt8(signatures.count))
  for slot in signatures {
    bytes += label(slot.signer, slot.role)
    appendLength(slot.signature.count, to: &bytes)
    bytes += slot.signature
  }
  return bytes
}

/// SignerReference followed by the role byte.
func label(_ signer: SignerReference, _ role: SignatureRole) -> Data {
  var bytes = Data()
  switch signer {
  case .rosterKey(let id):
    bytes += [0x01, UInt8(id.utf8.count)] + Data(id.utf8)
  case .sessionCertificate(let hash):
    bytes += [0x02] + hash
  case .developmentKey:
    bytes.append(0x03)
  }
  bytes.append(role.rawValue)
  return bytes
}

/// Replaces the header's signer list and audience (fields 11 and 12), keeping fields 1 to 10.
func header(_ object: SignedObject, signerList: Data, audience: Data) -> Data {
  let fixedPrefix = 6 + 1 + object.header.objectType.name.utf8.count + 16 + 16 + 8 + 8 + 8 + 8
  return object.encodedHeader.prefix(fixedPrefix) + signerList + Data([UInt8(audience.count)]) + audience
}

private func appendLength(_ count: Int, to bytes: inout Data) {
  bytes += withUnsafeBytes(of: UInt32(count).bigEndian) { Data($0) }
}

/// The signed message of docs/spec/signed-object.md: protected header followed by the body digest.
func signatureInput(of object: SignedObject) -> Data { object.encodedHeader + object.bodyDigest }

func context(for type: String) -> Data { Data("cerebryte/v1/object/\(type)".utf8) }

func flipping(_ data: Data, at offset: Int) -> Data {
  var copy = data
  copy[copy.startIndex + offset] ^= 0x01
  return copy
}

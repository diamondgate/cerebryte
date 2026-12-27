import CerebryteProtocol
import Foundation

/// Why a job spec's payload is not a box this node opens (docs/spec/sealed-box.md, "Opening"). ``reason`` is the
/// stable token of the refusal: the coordinator's at submit for the box's header, the worker's for the rest.
public enum PayloadSealRejection: Error, Equatable, Sendable {
  /// The payload is not a sealed box: it does not begin with the box version. Every payload is sealed; cleartext
  /// is refused everywhere, development fleets included.
  case notSealed
  /// The payload begins as a box, but the box's own checks refuse it; its reason is used as is.
  case box(SealedBoxRejection)

  public var reason: String {
    switch self {
    case .notSealed: "payload_not_sealed"
    case .box(let rejection): rejection.rawValue
    }
  }
}

extension JobSpecBody {
  /// The payload's box, its header read: whom it is sealed to. Reads no key, so the coordinator can route by it.
  public func sealedPayload() throws(PayloadSealRejection) -> SealedBox {
    guard let bytes = StrictJSONBody.bytes(base64: payload) else { throw .notSealed }
    // A box begins with its version, big-endian; anything else was never sealed, and is told apart from a box
    // that is malformed.
    guard bytes.count >= 2,
      bytes.prefix(2).elementsEqual(withUnsafeBytes(of: SealedBox.version.bigEndian, Array.init))
    else { throw .notSealed }
    do {
      return try SealedBox(parsing: bytes)
    } catch {
      throw .box(error)
    }
  }

  /// The payload opened as `node`, under the binding of the spec whose header is `header`: the padded plaintext's
  /// payload, before the payload's own rules. `privateKey` gives the private prekey held for a prekey id.
  public func openedPayload(
    of header: SignedObjectHeader, as node: String, minimumSuite: SignatureSuite,
    privateKey: (UUID) -> PrekeyPrivateKey?
  ) throws(PayloadSealRejection) -> Data {
    let box = try sealedPayload()
    do {
      return try box.open(
        as: node, binding: JobPayloadSeal.binding(of: header), minimumSuite: minimumSuite,
        privateKey: privateKey)
    } catch {
      throw .box(error)
    }
  }
}

/// Sealing a job's payload, for submitters (docs/spec/sealed-box.md).
public enum JobPayloadSeal {
  /// The binding of the payload of a job spec signed by `signer` in `fleetID` under `uniqueID`: the spec's own
  /// header, so the box opens in no other object.
  public static func binding(fleetID: UUID, signer: SignerReference, uniqueID: UUID) -> SealBinding {
    SealBinding(purpose: .jobPayload, fleetID: fleetID, signer: signer, uniqueID: uniqueID)
  }

  static func binding(of header: SignedObjectHeader) -> SealBinding {
    binding(fleetID: header.fleetID, signer: header.signer, uniqueID: header.uniqueID)
  }
}

/// The prekeys of a directory reply that a submitter may seal to, each checked against the submitter's own verified
/// roster: every check of a signed object but replay, since a prekey is read many times, by an active `node`
/// (docs/spec/sealed-box.md, "Prekeys"). The coordinator adds no authority, so what it sends is bounded before any
/// signature is checked: each prekey at most 64 KiB, copies by content hash or unique id dropped, and at most two
/// per node, since each costs a signature check and a trial encapsulation.
public struct DirectoryPrekeys: Sendable {
  /// A prekey left out, and why.
  public struct Refused: Equatable, Sendable {
    /// The node its header names, when it could be read.
    public let node: String?
    public let reason: String

    public init(node: String?, reason: String) {
      self.node = node
      self.reason = reason
    }
  }

  public static let maximumPrekeyBytes = 64 << 10
  public static let maximumPerNode = 2

  /// In the order the reply gave them.
  public let prekeys: [VerifiedPrekey]
  public let refused: [Refused]

  public init(
    _ encoded: [Data], under roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock
  ) {
    let verifier = PrekeyVerifier(roster: roster, highestEpochSeen: highestEpochSeen, clock: clock)
    let nodes = Set(roster.document.identities.filter { $0.kind == .node }.map(\.id))
    var seenContent: Set<Data> = []
    var seenIDs: Set<UUID> = []
    var perNode: [String: Int] = [:]
    var prekeys: [VerifiedPrekey] = []
    var refused: [Refused] = []
    for prekey in encoded {
      guard prekey.count <= Self.maximumPrekeyBytes else {
        refused.append(Refused(node: nil, reason: "prekey_too_large"))
        continue
      }
      guard let object = try? SignedObject(parsing: prekey) else {
        refused.append(Refused(node: nil, reason: SignedObjectRejection.malformed.rawValue))
        continue
      }
      guard seenContent.insert(object.contentHash).inserted, seenIDs.insert(object.header.uniqueID).inserted
      else { continue }
      guard case .rosterKey(let node) = object.header.signer, nodes.contains(node) else {
        refused.append(Refused(node: nil, reason: PrekeyRejection.signersNotAuthorized.reason))
        continue
      }
      guard perNode[node, default: 0] < Self.maximumPerNode else {
        refused.append(Refused(node: node, reason: "too_many_prekeys"))
        continue
      }
      perNode[node, default: 0] += 1
      do {
        prekeys.append(try verifier.check(prekey))
      } catch {
        refused.append(Refused(node: node, reason: error.reason))
      }
    }
    self.prekeys = prekeys
    self.refused = refused
  }
}

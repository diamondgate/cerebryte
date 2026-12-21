import CerebryteProtocol
import Crypto
import Foundation

/// Why the device refused the authority's key and prekey. ``reason`` is a stable string suitable as a metric label.
public enum AuthorityRejection: Error, Equatable, Sendable {
  /// The served key does not hash to the bundle's, or the prekey's signature does not verify under it.
  case authorityKeyMismatch
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// Not one identity signature by a roster identity or the development key.
  case signersNotAuthorized
  case body(StrictJSONBodyError)
  /// `public_key` is not an X-Wing public key of 1216 bytes that a box can be sealed to.
  case invalidPublicKey
  /// The console fields do not fit the signer: both present for a roster identity, both absent for the
  /// development key, a valid id and key, and a key other than the authority's.
  case invalidConsole

  public var reason: String {
    switch self {
    case .authorityKeyMismatch: "authority_key_mismatch"
    case .object(let rejection): rejection.rawValue
    case .signersNotAuthorized: "signers_not_authorized"
    case .body(let error): error.rawValue
    case .invalidPublicKey: "invalid_public_key"
    case .invalidConsole: "invalid_console"
    }
  }
}

/// The body of an `enrollment-prekey`: the authority's X-Wing public key and, from a production authority, the
/// console that approves enrollments and its presence key.
public struct EnrollmentPrekeyBody: Codable, Equatable, Sendable {
  public var publicKey: Data
  public var console: String?
  public var consolePresenceKey: Data?

  public init(publicKey: Data, console: String?, consolePresenceKey: Data?) {
    self.publicKey = publicKey
    self.console = console
    self.consolePresenceKey = consolePresenceKey
  }

  enum CodingKeys: String, CodingKey {
    case publicKey = "public_key"
    case console
    case consolePresenceKey = "console_presence_key"
  }
}

/// The authority as the device knows it once its key and prekey check out against the bundle: whom it seals its
/// request to, and whose signature it requires on the response.
public struct VerifiedAuthority: Sendable {
  public let fleetID: UUID
  /// How the authority signs: a vault node's roster id, or the development key.
  public let signer: SignerReference
  public let identityKey: CompositePublicKey
  /// The approving console and its presence key; nil for the development authority.
  public let console: String?
  public let consolePresenceKey: CompositePublicKey?
  /// The prekey object's unique id.
  public let prekeyID: UUID
  /// Unix seconds.
  public let expiresAt: Int64
  /// The `enrollment-prekey` exactly as checked.
  public let encoded: Data
  /// The X-Wing public key requests are sealed to.
  let publicKey: Data
  let recipient: SealRecipient

  public var isDevelopment: Bool { signer == .developmentKey }
}

/// The authority's prekey (docs/spec/enrollment.md, "Authority key"): an `enrollment-prekey` the device checks
/// against the key whose SHA-256 the bundle carries, not against a roster, since it holds none yet. Its own object
/// type keeps it apart from the `prekey` objects jobs are sealed to.
public enum AuthorityPrekey {
  public static let audience = "enrollment"
  /// Expiry minus issued-at, at most: 48 hours, as for node prekeys.
  public static let maximumLifetime: Int64 = 172_800

  /// Checks `encoded` and the served `authorityKey` (RFC 10073 encoding) against `bundle`: the key's hash, then
  /// every signed-object check under that key except replay, then the signer, then the body.
  public static func check(
    _ encoded: Data, authorityKey: Data, bundle: EnrollmentBundle, clock: any VerifyingClock
  ) throws(AuthorityRejection) -> VerifiedAuthority {
    guard EnrollmentBundle.authorityKeyHash(of: authorityKey) == bundle.authorityKeyHash,
      let key = try? CompositePublicKey(rawRepresentation: authorityKey)
    else { throw .authorityKeyMismatch }
    return try verify(encoded, key: key, fleetID: bundle.fleetID, clock: clock)
  }

  /// Every check of ``check(_:authorityKey:bundle:clock:)`` after the key's hash: what an authority also applies to
  /// its own prekey when it restores it, and a router to one it is to serve, under the key the roster or the fleet
  /// trust gives its signer.
  public static func verify(
    _ encoded: Data, key: CompositePublicKey, fleetID: UUID, clock: any VerifyingClock
  ) throws(AuthorityRejection) -> VerifiedAuthority {
    let header: SignedObjectHeader
    do {
      header = try SignedObject(parsing: encoded).header
    } catch {
      throw .object(error)
    }
    guard header.presenceSigner == nil, let recipientID = recipientID(of: header.signer) else {
      throw .signersNotAuthorized
    }
    let object: SignedObject
    do {
      object = try PinnedSigner(reference: header.signer, key: key).check(
        encoded, expecting: .enrollmentPrekey, fleetID: fleetID, maximumLifetime: maximumLifetime,
        clock: clock)
    } catch {
      throw error == .invalidSignature ? .authorityKeyMismatch : .object(error)
    }
    let body: EnrollmentPrekeyBody
    do {
      body = try StrictJSONBody.decode(EnrollmentPrekeyBody.self, from: object.body)
    } catch {
      throw .body(error)
    }
    let console = try console(of: body, signer: header.signer, authorityKey: key.rawRepresentation)
    guard let recipient = SealRecipient(id: recipientID, prekeyID: header.uniqueID, publicKey: body.publicKey)
    else { throw .invalidPublicKey }
    return VerifiedAuthority(
      fleetID: header.fleetID, signer: header.signer, identityKey: key, console: console?.id,
      consolePresenceKey: console?.key, prekeyID: header.uniqueID, expiresAt: header.expiresAt,
      encoded: encoded, publicKey: body.publicKey, recipient: recipient)
  }

  /// The id a box sealed to the authority names it by: its roster id, or `development-key`. Nil for a signer that
  /// cannot be an authority.
  public static func recipientID(of signer: SignerReference) -> String? {
    switch signer {
    case .rosterKey(let id): id
    case .developmentKey: "development-key"
    case .sessionCertificate: nil
    }
  }

  private static func console(
    of body: EnrollmentPrekeyBody, signer: SignerReference, authorityKey: Data
  ) throws(AuthorityRejection) -> (id: String, key: CompositePublicKey)? {
    switch (signer, body.console, body.consolePresenceKey) {
    case (.developmentKey, nil, nil):
      return nil
    case (.rosterKey, let id?, let raw?):
      guard Token.isValid(id), raw != authorityKey, let key = try? CompositePublicKey(rawRepresentation: raw)
      else { throw .invalidConsole }
      return (id, key)
    default:
      throw .invalidConsole
    }
  }
}

/// A one-key signer directory: the key the bundle pins, under the reference the object names. A device holds no
/// roster, so roster versions never make an object stale here.
struct PinnedSigner: SignerDirectory {
  let reference: SignerReference
  let key: CompositePublicKey

  var rosterVersion: UInt64 { .max }
  var rosterContentHash: Data { Data() }
  var acceptedUnderDevelopmentKey: Bool { reference == .developmentKey }

  func entry(for reference: SignerReference) -> DirectoryEntry? {
    guard reference == self.reference else { return nil }
    return DirectoryEntry(identityKey: key, presenceKey: nil, isActive: true, expiresAt: nil)
  }

  /// Every signed-object check under this one key, against the enrollment audience, recording nothing: the device
  /// checks each object once, against what it already holds.
  func check(
    _ encoded: Data, expecting type: ObjectType, fleetID: UUID, maximumLifetime: Int64,
    clock: any VerifyingClock
  ) throws(SignedObjectRejection) -> SignedObject {
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: fleetID, audiences: [AuthorityPrekey.audience], minimumSuite: .compositeMLDSA65ECDSAP256,
        maximumLifetimes: [type: maximumLifetime]),
      clock: clock, replayStore: InMemoryReplayStore())
    return try verifier.check(encoded, expecting: type, signers: self, highestEpochSeen: 0).object
  }
}

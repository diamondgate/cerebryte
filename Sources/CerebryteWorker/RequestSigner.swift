import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import Foundation

/// Signs the worker's requests as its node: under the roster version and epoch it holds, version 0 and epoch 0
/// before it holds any, so a reply or an authenticated refusal carries the chain from version 1. Requests are
/// signed at raw time, what the node's clock reads (docs/spec/time.md): the signer is made from the clock guard and
/// takes its raw clock, so it is never given guarded time.
struct RequestSigner: Sendable {
  let identity: NodeIdentity
  let fleetID: UUID
  private let clock: RawClock

  init(identity: NodeIdentity, fleetID: UUID, signingBy clockGuard: ClockGuard) {
    self.identity = identity
    self.fleetID = fleetID
    clock = clockGuard.rawClock
  }

  /// How long each request stays valid: long enough to ride out a short outage resending the same bytes.
  static func lifetime(of type: ObjectType) -> Int64 { type == .attemptResult ? 600 : 120 }

  func sign(_ type: ObjectType, body: some Encodable, under held: HeldRoster?) throws -> SignedRequest {
    try sign(
      type, body: body, under: held, lifetime: Self.lifetime(of: type),
      audience: JobObjects.audience(for: type))
  }

  /// Signs at `instant`, a reading of the raw clock the body was made from, so a body that carries its time agrees
  /// with the header.
  func sign(
    _ type: ObjectType, at instant: SigningInstant, body: some Encodable, under held: HeldRoster?
  ) throws -> SignedRequest {
    try sign(
      type, at: instant, body: body, rosterVersion: held?.head.rosterVersion ?? 0,
      epoch: held?.highestEpochSeen ?? 0, lifetime: Self.lifetime(of: type),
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
    _ type: ObjectType, at instant: SigningInstant? = nil, body: some Encodable, rosterVersion: UInt64,
    epoch: UInt64, lifetime: Int64, audience: String
  ) throws -> SignedRequest {
    let object = try RosterKeySigner(
      id: identity.nodeID, key: identity.signingKey, fleetID: fleetID, clock: clock
    ).sign(
      type, at: instant ?? SigningInstant(clock), body: body, rosterVersion: rosterVersion, epoch: epoch,
      lifetime: lifetime, audience: audience)
    return SignedRequest(encoded: object.encoded, expiresAt: object.header.expiresAt)
  }
}

/// A signed request and when it stops being valid.
struct SignedRequest: Equatable, Sendable {
  let encoded: Data
  let expiresAt: Int64
}

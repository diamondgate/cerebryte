import CerebryteEnrollment
import CerebryteProtocol
import CerebryteTestSupport
import Foundation

@testable import cerebryte_dev

/// A node's request under `issued`, prepared as a worker prepares it, with a software `key` and a remote
/// confirmation: what `cerebryte-worker enroll` would send.
func deviceRequest(
  _ issued: DevelopmentFleet.IssuedToken, id: String, key: SoftwareCompositeSigningKey,
  fleetDirectory: String,
  clock: any VerifyingClock & SigningClock
) throws -> (pending: PendingEnrollment, replyKey: PrekeyPrivateKey) {
  let replyKey = try PrekeyPrivateKey()
  let authority = try AuthorityPrekey.check(
    issued.prekey.object,
    authorityKey: try DevelopmentFleet.loadKey(fleetDirectory: fleetDirectory).publicKey.rawRepresentation,
    bundle: issued.bundle, clock: clock)
  let pending = try PendingEnrollment(
    bundle: issued.bundle, authority: authority, kind: .node, id: id,
    identityKey: EnrollmentKey(signer: key, protection: KeyProtection(mldsa: .software, ecdsa: .software)),
    replyKey: replyKey, confirmation: .remote)
  return (pending, replyKey)
}

/// Enrolls node `id` with `key` into the development fleet in `fleetDirectory` as an operator would: a token for
/// the worker role, the node's request taken in, and approved with the words it shows.
@discardableResult
func enrollNode(
  _ id: String, key: SoftwareCompositeSigningKey, labels: [String] = ["macos"],
  caps: CapacityCaps = CapacityCaps(memoryBytes: 32 << 30, cpuMillis: 8_000), fleetDirectory: String,
  clock: any VerifyingClock & SigningClock
) throws -> DevelopmentFleet.Approved {
  let grant = EnrollmentGrant(
    kind: .node, id: id, owner: "operator", deviceClass: "mac", labels: labels,
    bindings: [RoleBinding(role: "worker", scope: nil, expires: nil)], capacityCaps: caps)
  let issued = try DevelopmentFleet.issueToken(
    fleetDirectory: fleetDirectory, grant: grant, addressHint: "http://127.0.0.1:23732", clock: clock)
  let device = try deviceRequest(issued, id: id, key: key, fleetDirectory: fleetDirectory, clock: clock)
  _ = try DevelopmentFleet.receiveRequests(
    fleetDirectory: fleetDirectory,
    answer: try JSONSerialization.data(withJSONObject: [
      "requests": [device.pending.envelope.encoded.base64EncodedString()]
    ]), clock: clock)
  return try DevelopmentFleet.approve(
    fleetDirectory: fleetDirectory, requestID: device.pending.requestID,
    typedWords: { device.pending.fingerprint.typedWords.joined(separator: " ") }, clock: clock)
}

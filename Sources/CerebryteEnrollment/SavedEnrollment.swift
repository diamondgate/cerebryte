import CerebryteProtocol
import Foundation

/// A pending enrollment could not be saved, or its saved form could not be restored: not one
/// ``PendingEnrollment/saved()`` wrote, or its parts do not belong together.
public struct SavedEnrollmentError: Error, Equatable, Sendable {}

/// A pending enrollment as the device keeps it between sending its request and adopting the answer, so a restart
/// resumes it: the authority's key and `enrollment-prekey`, the claim sent and the envelope that carried it. Public
/// keys and a sealed box only; the token is inside the box, and the reply key's private half is kept apart.
private struct SavedEnrollment: Codable {
  var authorityKey: Data
  var prekey: Data
  var claim: EnrollmentClaim
  var envelope: Data

  enum CodingKeys: String, CodingKey {
    case authorityKey = "authority_key"
    case prekey, claim, envelope
  }
}

extension PendingEnrollment {
  /// Strict I-JSON that ``init(restoring:)`` takes back.
  public func saved() throws(SavedEnrollmentError) -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    do {
      return try encoder.encode(
        SavedEnrollment(
          authorityKey: authority.identityKey.rawRepresentation, prekey: authority.encoded, claim: claim,
          envelope: envelope.encoded))
    } catch {
      throw SavedEnrollmentError()
    }
  }

  /// Restores what ``saved()`` kept. The prekey is checked again under the authority's key, which must be the one the
  /// claim names by its hash, with every check of its signature and shape. Its time is not checked again: the
  /// request was sealed to it while it was valid, and only the response's checks depend on it now.
  public init(restoring saved: Data) throws(SavedEnrollmentError) {
    guard let parts = try? StrictJSONBody.decode(SavedEnrollment.self, from: saved),
      let envelope = try? EnrollmentEnvelope(parsing: parts.envelope),
      envelope.requestID == parts.claim.requestID,
      EnrollmentBundle.authorityKeyHash(of: parts.authorityKey) == parts.claim.authorityKeyHash,
      let key = try? CompositePublicKey(rawRepresentation: parts.authorityKey),
      let header = try? SignedObject(parsing: parts.prekey).header,
      let authority = try? AuthorityPrekey.verify(
        parts.prekey, key: key, fleetID: parts.claim.fleetID, clock: IssuedAtClock(seconds: header.issuedAt))
    else { throw SavedEnrollmentError() }
    self.init(authority: authority, claim: parts.claim, envelope: envelope)
  }
}

/// The time an object was issued at, for checks that are not about its time.
private struct IssuedAtClock: VerifyingClock {
  let seconds: Int64
  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}

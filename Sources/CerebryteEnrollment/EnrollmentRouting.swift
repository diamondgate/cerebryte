import CerebryteProtocol
import Foundation

/// The authority's messages to the coordinator that routes enrollment (docs/spec/enrollment.md, "Routing"). Both are
/// signed by the authority alone, as a checkpoint is, and addressed to the coordinator.
public enum EnrollmentRouting {
  public static let audience = "coordinator"
  /// The longest an `enrollment-token` may live: a token's own lifetime.
  public static let tokenLifetime = EnrollmentToken.lifetime
  /// The longest an `enrollment-pending` may live: like every request answered at once.
  public static let pendingLifetime: Int64 = 120
}

/// The body of an `enrollment-token`: the public id of the token whose request slot it opens.
public struct EnrollmentTokenBody: Codable, Equatable, Sendable {
  public var tokenID: UUID

  public init(tokenID: UUID) { self.tokenID = tokenID }

  enum CodingKeys: String, CodingKey {
    case tokenID = "token_id"
  }
}

/// The body of an `enrollment-pending`: empty.
public struct EnrollmentPendingBody: Codable, Equatable, Sendable {
  public init() {}
}

import CerebryteMetrics

/// Who a signed operation answered outside a session is charged to (docs/operations.md, "Rate limits").
public enum AdmittedSigner: Equatable, Sendable {
  /// A roster identity, charged to its own request budget.
  case identity(String)
  /// The roster's or a clock reset's authority, which is no roster identity: it has no budget, and the cap on
  /// verifications alone bounds it. It charges nothing, so it may only come from the result of `checkAuthority`,
  /// never from a signer the request itself names.
  case authority
}

/// What the coordinator admits of a signed operation no session carries, at the two points of the queue's checks it
/// applies at (docs/operations.md, "Rate limits"): around the check of its signatures, which nothing has
/// authenticated yet; and once it verified and is authorized, in the transaction that records it against replay,
/// before it has any effect, so a copy is never charged and a refusal records nothing: the same bytes may be sent
/// again.
public protocol OutsideSessionAdmission: Sendable {
  /// Runs `check`, which verifies the signatures of a request for `operation`; refused `verification_busy`, without
  /// running it, while as many checks run as the coordinator allows.
  func verifying<T>(
    _ operation: OperationLabel, _ check: () throws(QueueRejection) -> T
  ) throws(QueueRejection) -> T

  /// Charges a request by `signer` before it has any effect; refused `rate_limited` when the signer is over its
  /// budget.
  func charge(_ signer: AdmittedSigner) throws(QueueRejection)
}

extension JobQueue {
  /// Runs `check`, which verifies the signatures of a request for `operation`, through `admission` when it came
  /// outside a session; inside one, `admission` is nil and nothing bounds it.
  nonisolated func verifying<T>(
    _ operation: OperationLabel, by admission: (any OutsideSessionAdmission)?,
    _ check: () throws(QueueRejection) -> T
  ) throws(QueueRejection) -> T {
    guard let admission else { return try check() }
    return try admission.verifying(operation, check)
  }
}

import CerebryteCore
import CerebryteMetrics
import CerebryteQueue
import CerebryteSessionServer
import Logging
import Synchronization

/// What bounds signed requests and hellos (docs/operations.md, "Rate limits"): each identity's budgets, and the cap
/// on checks of signatures nothing has authenticated yet. The coordinator holds one, which every listener's requests
/// and sessions share. Outside a session, it is what the queue admits a signed request by.
final class SignedRequestLimits: OutsideSessionAdmission {
  let rateLimits: RateLimits
  let verifications: VerificationSlots

  init(
    settings: RateLimitSettings, elapsed: @escaping @Sendable () -> Duration, metrics: MetricRegistry,
    alerts: AlertSink, logger: Logger
  ) {
    rateLimits = RateLimits(
      settings: settings, elapsed: elapsed, metrics: metrics, alerts: alerts, logger: logger)
    verifications = VerificationSlots(
      maximum: settings.verificationsMaximum, elapsed: elapsed, metrics: metrics, logger: logger)
  }

  func verifying<T>(
    _ operation: OperationLabel, _ check: () throws(QueueRejection) -> T
  ) throws(QueueRejection) -> T {
    guard let checked = try verifications.run(operation, check) else { throw .verificationBusy }
    return checked
  }

  /// Charges an identity's request to its request budget, the budget its requests inside a session are charged to.
  /// An authority has none.
  func charge(_ signer: AdmittedSigner) throws(QueueRejection) {
    guard case .identity(let identity) = signer else { return }
    if let wait = rateLimits.charge(.request, to: identity) { throw .rateLimited(retryAfterSeconds: wait) }
  }
}

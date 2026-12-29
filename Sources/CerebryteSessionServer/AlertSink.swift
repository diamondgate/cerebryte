import CerebryteMetrics
import CerebryteProtocol
import Logging

/// Where every alert of the process goes, until the alert webhook exists: logged as a warning whose message is
/// the alert's stable token, with `alert` `true` among its metadata so alert rules tell it from the line logged for
/// every occurrence, and counted in `alerts_total` and `alert_last_raised_timestamp_seconds`. Built once, at
/// composition, and handed to everything that raises one.
public struct AlertSink: Sendable {
  private let metrics: MetricRegistry
  private let clock: any WallClock
  private let logger: Logger

  public init(metrics: MetricRegistry, clock: any WallClock, logger: Logger) {
    self.metrics = metrics
    self.clock = clock
    self.logger = logger
  }

  public func raise(_ alert: AlertLabel, _ details: Logger.Metadata = [:]) {
    metrics.increment(MetricCatalog.alertsTotal, labels: [LabelValue(alert)])
    metrics.set(
      MetricCatalog.alertLastRaisedTimestampSeconds, to: clock.now().timeIntervalSince1970,
      labels: [LabelValue(alert)])
    var metadata = details
    metadata["alert"] = "true"
    logger.warning("\(alert.rawValue)", metadata: metadata)
  }
}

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

  /// Raises `alert`. Its line names, as its source, the module of `fileID`, the file that raised it, as a line logged
  /// there itself would.
  public func raise(_ alert: AlertLabel, _ details: Logger.Metadata = [:], fileID: String = #fileID) {
    metrics.increment(MetricCatalog.alertsTotal, labels: [LabelValue(alert)])
    metrics.set(
      MetricCatalog.alertLastRaisedTimestampSeconds, to: clock.now().timeIntervalSince1970,
      labels: [LabelValue(alert)])
    var metadata = details
    metadata["alert"] = "true"
    logger.warning("\(alert.rawValue)", metadata: metadata, source: Self.module(of: fileID))
  }

  /// The module a `#fileID` names, as swift-log reads a line's default source from it (its internal
  /// `Logger.currentModule(fileID:)`): what comes before the first `/`, a raw identifier's backticks kept; `n/a` when
  /// there is none.
  static func module(of fileID: String) -> String {
    let utf8 = fileID.utf8
    var start = utf8.startIndex
    if utf8.first == UInt8(ascii: "`") {
      guard let closing = utf8.dropFirst().firstIndex(of: UInt8(ascii: "`")) else { return "n/a" }
      start = utf8.index(after: closing)
    }
    guard let slash = utf8[start...].firstIndex(of: UInt8(ascii: "/")) else { return "n/a" }
    return String(fileID[..<slash])
  }
}

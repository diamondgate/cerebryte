import CerebryteProtocol
import CerebryteSessionServer
import CerebryteStorage
import Logging

/// The gateway's settings (docs/operations.md, "Gateway settings"): the coordinator's session, rate-limit and clock
/// guard settings, by the same names and in the same ranges, which the gateway applies again to the sessions it
/// answers, how often it reads the directory, its link to the coordinator: the exchanges it takes in flight, how long it
/// waits to dial it again and how long it may be down before an alert; and the bounds of its model requests: the most
/// of a provider's reply it holds, how many replies it holds at once, how many bytes of replies read to their end it
/// keeps, how long it keeps them, how long it keeps their rows, and how long a request to the provider may take; and
/// the bounds of what they spend: how many each identity may start a minute, the budgets and when the gateway's raises
/// an alert, and how long the usage journal is kept.
public struct GatewaySettings: Equatable, Sendable {
  public var sessions = SessionSettings()
  public var rateLimits = RateLimitSettings()
  public var clock = ClockGuardSettings()
  /// Seconds between reads of the directory in the gateway's session with the coordinator.
  public var rosterRefreshSeconds: Int64 = 300

  public static let rosterRefreshName = "roster_refresh_seconds"
  public static let rosterRefreshRange: ClosedRange<Int64> = 30...3_600

  /// Exchanges in flight on the gateway's link at most, of the same name and range as the coordinator's: a hello read
  /// and its accept not yet written whole, or a frame and its answer. One that finds every place taken is answered at
  /// once with 503 `responder_unavailable` and nothing done. The gateway closes the link for it only if its answers
  /// given at once go unwritten past 1,024, the most exchanges any coordinator may hold in flight. The gateway cannot
  /// learn the coordinator's setting, and counts an exchange longer than the coordinator does, so it is best set at
  /// least as high (docs/spec/link.md, "Limits").
  public var linkExchangesInFlight: Int64 = Link.defaultExchangesInFlight

  public static let linkExchangesInFlightName = "link_exchanges_in_flight"
  public static let linkExchangesInFlightRange = Link.exchangesInFlightRange

  /// Seconds the shortest wait before the gateway dials its link again is: each wait is drawn at random from this up
  /// to a bound that starts here and doubles with each dial that fails in turn, up to `link_retry_max_seconds`
  /// (docs/operations.md, "Gateway settings").
  public var linkRetryInitialSeconds: Int64 = 1

  public static let linkRetryInitialName = "link_retry_initial_seconds"
  public static let linkRetryInitialRange: ClosedRange<Int64> = 1...30

  /// Seconds a wait before the gateway dials its link again may be at most; a dial refused for what something else
  /// has to change first waits from half this to this.
  public var linkRetryMaxSeconds: Int64 = 60

  public static let linkRetryMaxName = "link_retry_max_seconds"
  public static let linkRetryMaxMaximum: Int64 = 600
  /// From 10, and never below `link_retry_initial_seconds`, kept within its range so this is always a range: one out
  /// of it is refused before this is checked.
  public var linkRetryMaxRange: ClosedRange<Int64> {
    let initial = min(
      max(linkRetryInitialSeconds, Self.linkRetryInitialRange.lowerBound),
      Self.linkRetryInitialRange.upperBound)
    return max(10, initial)...Self.linkRetryMaxMaximum
  }

  /// Seconds the gateway's link may be down, from its start or from when the last link signed in was lost, before
  /// `model_link_down` is raised, once for each time it is down.
  public var linkDownAlertSeconds: Int64 = 300

  public static let linkDownAlertName = "link_down_alert_seconds"
  public static let linkDownAlertRange: ClosedRange<Int64> = 60...3_600

  /// Seconds a wait before the gateway dials its link again may be at most after a refusal only a change to the
  /// gateway or its configuration mends: each wait is drawn at random from `link_retry_initial_seconds` up to this.
  public var linkRetryStoppedSeconds: Int64 = 900

  public static let linkRetryStoppedName = "link_retry_stopped_seconds"
  public static let linkRetryStoppedRange: ClosedRange<Int64> = 300...3_600

  /// Bytes of a provider's reply the gateway holds for a model request at most; past them it cuts the reply
  /// (docs/spec/gateway.md, "The reply").
  public var modelReplyMaxBytes: Int64 = 32 << 20

  public static let modelReplyMaxName = "model_reply_max_bytes"
  public static let modelReplyMaxRange: ClosedRange<Int64> = (1 << 20)...(128 << 20)

  /// Model requests of one identity running, or ended with their end not yet read, at once, at most; past it a start
  /// is refused `over_capacity` (docs/spec/gateway.md, "Capacity").
  public var modelStreamsPerIdentity: Int64 = 2

  public static let modelStreamsPerIdentityName = "model_streams_per_identity"
  public static let modelStreamsPerIdentityRange: ClosedRange<Int64> = 1...16

  /// Model requests running, or ended with their end not yet read, at once, at most, whoever sent them.
  public var modelStreamsTotal: Int64 = 8

  public static let modelStreamsTotalName = "model_streams_total"
  public static let modelStreamsTotalRange: ClosedRange<Int64> = 1...64

  /// Bytes of the replies whose end a read gave that the gateway keeps at most, of every identity, so a read of one
  /// again gives the same; past them it lets go of the oldest of the identity that holds the most. Never less than
  /// one reply's most, so any reply can be kept.
  public var modelRetainedBytes: Int64 = 64 << 20

  public static let modelRetainedName = "model_retained_bytes"
  public static let modelRetainedMaximum: Int64 = 1 << 30
  /// From `model_reply_max_bytes`, kept within the most so the range is always one: a `model_reply_max_bytes` out of
  /// its own range is refused before this is checked.
  public var modelRetainedRange: ClosedRange<Int64> {
    min(modelReplyMaxBytes, Self.modelRetainedMaximum)...Self.modelRetainedMaximum
  }

  /// Seconds a reply's log is kept once it ended, whether or not a read gave its end. The least is what the docs
  /// promise a client.
  public var modelReplyRetentionSeconds: Int64 = 120

  public static let modelReplyRetentionName = "model_reply_retention_seconds"
  public static let modelReplyRetentionRange: ClosedRange<Int64> = 120...3_600

  /// Seconds a running request no read began for is kept; then it is abandoned and its log let go. The least is what
  /// the docs promise a client that reads at least that often.
  public var modelReplyAbandonSeconds: Int64 = 30

  public static let modelReplyAbandonName = "model_reply_abandon_seconds"
  public static let modelReplyAbandonRange: ClosedRange<Int64> = 30...600

  /// Seconds an ended model request's row is kept. The least is the longest its object's replay record is held
  /// after the request was committed, and the most the system clock may be behind guarded time while work goes on,
  /// `clock_backwards_limit_seconds`, so no row is let go while a copy of its object could still be a repeat.
  public var modelRequestRetentionSeconds: Int64 = 86_400

  public static let modelRequestRetentionName = "model_request_retention_seconds"
  public static let modelRequestRetentionMaximum: Int64 = 34_560_000
  /// From the replay window and the backwards limit, that limit kept within its range, so this is always a range: one
  /// out of it is refused before this is checked.
  public var modelRequestRetentionRange: ClosedRange<Int64> {
    let backwards = ClockGuardSettings.backwardsLimitRange
    let limit = min(max(clock.backwardsLimitSeconds, backwards.lowerBound), backwards.upperBound)
    return (ModelRequests.replayWindow + limit)...Self.modelRequestRetentionMaximum
  }

  /// Seconds a request to the provider may take at most, from when it is sent to its reply's last byte; past them the
  /// request ends (docs/spec/gateway.md, "The provider"). 1800 gives a reply of 64,000 output tokens about 36 tokens
  /// a second.
  public var modelRequestMaxSeconds: Int64 = 1_800

  public static let modelRequestMaxName = "model_request_max_seconds"
  public static let modelRequestMaxRange: ClosedRange<Int64> = 60...3_600

  /// Seconds a request to the provider may wait at most for its next byte: for the reply's head once it is sent,
  /// then between the reply's bytes; past them the request ends.
  public var modelRequestIdleSeconds: Int64 = 300

  public static let modelRequestIdleName = "model_request_idle_seconds"
  public static let modelRequestIdleRange: ClosedRange<Int64> = 30...600

  /// Model requests one identity may start a minute at most; past it a start is refused `rate_limited`
  /// (docs/spec/gateway.md, "Starting").
  public var modelStartsPerMinute: Int64 = 30

  public static let modelStartsPerMinuteName = "model_starts_per_minute"
  public static let modelStartsPerMinuteRange: ClosedRange<Int64> = 1...600

  /// Usage reads one identity may make a minute at most; past it a read is refused `rate_limited`
  /// (docs/spec/gateway.md, "Reading the journal").
  public var modelUsageReadsPerMinute: Int64 = 6

  public static let modelUsageReadsPerMinuteName = "model_usage_reads_per_minute"
  public static let modelUsageReadsPerMinuteRange: ClosedRange<Int64> = 1...120

  /// Months the usage journal keeps a request, the current month counted (docs/spec/gateway.md, "The usage journal").
  public var modelUsageRetentionMonths: Int64 = 13

  public static let modelUsageRetentionName = "model_usage_retention_months"
  public static let modelUsageRetentionRange: ClosedRange<Int64> = 2...120

  /// What one identity's model requests may be charged in a UTC day, in whole USD; nil for no limit, `unlimited`
  /// as it is given (docs/spec/gateway.md, "Budgets"). None is a hard cap: to stop a device spending, revoke its
  /// grant, so 0 is refused.
  public var modelBudgetDeviceDailyUSD: Int64? = 10

  public static let modelBudgetDeviceDailyName = "model_budget_device_daily_usd"
  public static let modelBudgetDeviceDailyRange: ClosedRange<Int64> = 1...100_000

  /// What one identity's model requests may be charged in a UTC month, in whole USD; nil for no limit.
  public var modelBudgetDeviceMonthlyUSD: Int64? = 100

  public static let modelBudgetDeviceMonthlyName = "model_budget_device_monthly_usd"
  public static let modelBudgetDeviceMonthlyRange: ClosedRange<Int64> = 1...1_000_000

  /// What every model request of this gateway may be charged in a UTC month, in whole USD; nil for no limit. Two
  /// gateways count separately.
  public var modelBudgetFleetMonthlyUSD: Int64? = 300

  public static let modelBudgetFleetMonthlyName = "model_budget_fleet_monthly_usd"
  public static let modelBudgetFleetMonthlyRange: ClosedRange<Int64> = 1...10_000_000

  /// The percent of `model_budget_fleet_monthly_usd` at which what the gateway's month counts raises
  /// `model_fleet_budget_threshold`, once a month (docs/spec/gateway.md, "Budgets").
  public var modelFleetBudgetAlertPercent: Int64 = 80

  public static let modelFleetBudgetAlertPercentName = "model_fleet_budget_alert_percent"
  public static let modelFleetBudgetAlertPercentRange: ClosedRange<Int64> = 1...100

  public init() {}

  /// Refuses the first setting outside its range, by its name and range.
  public func validate() throws(GatewaySettingOutOfRange) {
    do {
      try sessions.validate()
    } catch {
      throw GatewaySettingOutOfRange(name: error.name, value: error.value, range: error.range)
    }
    do {
      try rateLimits.validate()
    } catch {
      throw GatewaySettingOutOfRange(name: error.name, value: error.value, range: error.range)
    }
    do {
      try clock.validate()
    } catch {
      throw GatewaySettingOutOfRange(name: error.name, value: error.value, range: error.range)
    }
    guard Self.rosterRefreshRange.contains(rosterRefreshSeconds) else {
      throw GatewaySettingOutOfRange(
        name: Self.rosterRefreshName, value: rosterRefreshSeconds, range: Self.rosterRefreshRange)
    }
    for setting in links + models where !setting.range.contains(setting.value) {
      throw GatewaySettingOutOfRange(name: setting.name, value: setting.value, range: setting.range)
    }
    for setting in budgets {
      guard let value = setting.value, !setting.range.contains(value) else { continue }
      throw GatewaySettingOutOfRange(
        name: setting.name, value: value, range: setting.range, unlimitedAllowed: true)
    }
  }

  /// The budget settings, each with its value, range and default, nil for unlimited.
  var budgets: [(name: String, value: Int64?, range: ClosedRange<Int64>, standard: Int64?)] {
    let standard = GatewaySettings()
    return [
      (
        Self.modelBudgetDeviceDailyName, modelBudgetDeviceDailyUSD, Self.modelBudgetDeviceDailyRange,
        standard.modelBudgetDeviceDailyUSD
      ),
      (
        Self.modelBudgetDeviceMonthlyName, modelBudgetDeviceMonthlyUSD, Self.modelBudgetDeviceMonthlyRange,
        standard.modelBudgetDeviceMonthlyUSD
      ),
      (
        Self.modelBudgetFleetMonthlyName, modelBudgetFleetMonthlyUSD, Self.modelBudgetFleetMonthlyRange,
        standard.modelBudgetFleetMonthlyUSD
      ),
    ]
  }

  /// The link's settings, each with its value, range and default.
  private var links: [(name: String, value: Int64, range: ClosedRange<Int64>, standard: Int64)] {
    let standard = GatewaySettings()
    return [
      (
        Self.linkExchangesInFlightName, linkExchangesInFlight, Self.linkExchangesInFlightRange,
        standard.linkExchangesInFlight
      ),
      (
        Self.linkRetryInitialName, linkRetryInitialSeconds, Self.linkRetryInitialRange,
        standard.linkRetryInitialSeconds
      ),
      (Self.linkRetryMaxName, linkRetryMaxSeconds, linkRetryMaxRange, standard.linkRetryMaxSeconds),
      (Self.linkDownAlertName, linkDownAlertSeconds, Self.linkDownAlertRange, standard.linkDownAlertSeconds),
      (
        Self.linkRetryStoppedName, linkRetryStoppedSeconds, Self.linkRetryStoppedRange,
        standard.linkRetryStoppedSeconds
      ),
    ]
  }

  /// The model request settings, each with its value, range and default.
  private var models: [(name: String, value: Int64, range: ClosedRange<Int64>, standard: Int64)] {
    let standard = GatewaySettings()
    return [
      (Self.modelReplyMaxName, modelReplyMaxBytes, Self.modelReplyMaxRange, standard.modelReplyMaxBytes),
      (
        Self.modelStreamsPerIdentityName, modelStreamsPerIdentity, Self.modelStreamsPerIdentityRange,
        standard.modelStreamsPerIdentity
      ),
      (
        Self.modelStreamsTotalName, modelStreamsTotal, Self.modelStreamsTotalRange, standard.modelStreamsTotal
      ),
      (Self.modelRetainedName, modelRetainedBytes, modelRetainedRange, standard.modelRetainedBytes),
      (
        Self.modelReplyRetentionName, modelReplyRetentionSeconds, Self.modelReplyRetentionRange,
        standard.modelReplyRetentionSeconds
      ),
      (
        Self.modelReplyAbandonName, modelReplyAbandonSeconds, Self.modelReplyAbandonRange,
        standard.modelReplyAbandonSeconds
      ),
      (
        Self.modelRequestRetentionName, modelRequestRetentionSeconds, modelRequestRetentionRange,
        standard.modelRequestRetentionSeconds
      ),
      (
        Self.modelRequestMaxName, modelRequestMaxSeconds, Self.modelRequestMaxRange,
        standard.modelRequestMaxSeconds
      ),
      (
        Self.modelRequestIdleName, modelRequestIdleSeconds, Self.modelRequestIdleRange,
        standard.modelRequestIdleSeconds
      ),
      (
        Self.modelStartsPerMinuteName, modelStartsPerMinute, Self.modelStartsPerMinuteRange,
        standard.modelStartsPerMinute
      ),
      (
        Self.modelUsageReadsPerMinuteName, modelUsageReadsPerMinute, Self.modelUsageReadsPerMinuteRange,
        standard.modelUsageReadsPerMinute
      ),
      (
        Self.modelUsageRetentionName, modelUsageRetentionMonths, Self.modelUsageRetentionRange,
        standard.modelUsageRetentionMonths
      ),
      (
        Self.modelFleetBudgetAlertPercentName, modelFleetBudgetAlertPercent,
        Self.modelFleetBudgetAlertPercentRange, standard.modelFleetBudgetAlertPercent
      ),
    ]
  }

  /// Each setting with its value and default.
  var values: [(name: String, value: Int64, standard: Int64)] {
    sessions.values + rateLimits.values + clock.values
      + [(Self.rosterRefreshName, rosterRefreshSeconds, GatewaySettings().rosterRefreshSeconds)]
      + (links + models).map { ($0.name, $0.value, $0.standard) }
  }

  /// Warns of each setting not at its default, so a change to one is seen in the log: a budget without a limit as
  /// `unlimited`, and each of `others`, the scrape listener's, as its own.
  func warnOfChanges(_ logger: Logger, others: [(name: String, value: Int64, standard: Int64)] = []) {
    let given = budgets.map { ($0.name, Self.text(of: $0.value), Self.text(of: $0.standard)) }
    for (name, value, standard) in (values + others).map({ ($0.name, "\($0.value)", "\($0.standard)") })
      + given
    where value != standard {
      logger.warning(
        "gateway_setting_changed",
        metadata: ["setting": "\(name)", "value": "\(value)", "default": "\(standard)"])
    }
  }

  /// A budget as it is given: its whole USD, or `unlimited`.
  public static func text(of budget: Int64?) -> String { budget.map { "\($0)" } ?? unlimited }

  /// How a budget with no limit is given.
  public static let unlimited = "unlimited"
}

/// A gateway setting outside its range: the gateway does not start.
public struct GatewaySettingOutOfRange: Error, Equatable, CustomStringConvertible {
  public let name: String
  public let value: Int64
  public let range: ClosedRange<Int64>
  /// Whether the setting may also be `unlimited`, as a budget may.
  var unlimitedAllowed = false

  public var description: String {
    "\(name) is \(value); it must be from \(range.lowerBound) to \(range.upperBound)"
      + (unlimitedAllowed ? ", or \(GatewaySettings.unlimited)" : "")
  }
}

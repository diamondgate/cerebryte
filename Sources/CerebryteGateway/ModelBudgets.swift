import Foundation

/// The UTC day and month a request counts in (docs/spec/gateway.md, "Budgets"), fixed at its commit from guarded
/// time, and when each ends: settlement never moves a request to another.
struct UsagePeriod: Equatable, Sendable {
  /// `YYYY-MM-DD`.
  let day: String
  /// `YYYY-MM`.
  let month: String
  /// Unix seconds of the next day's start, and of the next month's.
  let dayEnds: Int64
  let monthEnds: Int64

  private static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
    return calendar
  }()

  /// The period of the Unix second `seconds`.
  init(at seconds: Int64) {
    let calendar = Self.calendar
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    let (year, month, day) = (parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    self.day = String(format: "%04d-%02d-%02d", year, month, day)
    self.month = String(format: "%04d-%02d", year, month)
    let startOfDay = calendar.startOfDay(for: date)
    let startOfMonth = calendar.date(from: DateComponents(year: year, month: month)) ?? startOfDay
    dayEnds = Self.seconds(calendar.date(byAdding: .day, value: 1, to: startOfDay))
    monthEnds = Self.seconds(calendar.date(byAdding: .month, value: 1, to: startOfMonth))
  }

  /// The month `count` months before this one, `YYYY-MM`.
  func month(before count: Int) -> String {
    let start = Date(timeIntervalSince1970: TimeInterval(monthEnds))
    let earlier = Self.calendar.date(byAdding: .month, value: -(count + 1), to: start) ?? start
    let parts = Self.calendar.dateComponents([.year, .month], from: earlier)
    return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
  }

  /// The earliest month a journal that keeps `months` months, this one counted, keeps, `YYYY-MM`.
  func earliestMonth(keeping months: Int64) -> String { month(before: Int(months) - 1) }

  /// The Unix second the UTC day `text`, `YYYY-MM-DD`, starts; nil for text that is not a day in that form, such as
  /// `2027-02-30`.
  static func start(ofDay text: String) -> Int64? {
    let parts = text.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.map(\.utf8.count) == [4, 2, 2],
      parts.allSatisfy({ $0.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } }),
      let date = calendar.date(
        from: DateComponents(year: Int(parts[0]), month: Int(parts[1]), day: Int(parts[2])))
    else { return nil }
    let start = seconds(date)
    return UsagePeriod(at: start).day == text ? start : nil
  }

  private static func seconds(_ date: Date?) -> Int64 {
    Int64((date ?? .distantFuture).timeIntervalSince1970)
  }
}

/// A budget a start must fit (docs/spec/gateway.md, "Budgets"), as a refusal names it.
enum Budget: String, Sendable, CaseIterable {
  /// The signer's spending in the UTC day.
  case deviceDay = "device_day"
  /// The signer's spending in the UTC month.
  case deviceMonth = "device_month"
  /// The whole gateway's spending in the UTC month.
  case fleetMonth = "fleet_month"

  /// When the budget of `period` starts again.
  func resets(_ period: UsagePeriod) -> Int64 {
    self == .deviceDay ? period.dayEnds : period.monthEnds
  }
}

/// Each budget's limit in millionths of a USD, from the gateway's settings; nil for one that is unlimited.
struct BudgetLimits: Equatable, Sendable {
  let deviceDay: UInt64?
  let deviceMonth: UInt64?
  let fleetMonth: UInt64?

  init(_ settings: GatewaySettings) {
    func microUSD(_ usd: Int64?) -> UInt64? { usd.map { UInt64($0) * 1_000_000 } }
    deviceDay = microUSD(settings.modelBudgetDeviceDailyUSD)
    deviceMonth = microUSD(settings.modelBudgetDeviceMonthlyUSD)
    fleetMonth = microUSD(settings.modelBudgetFleetMonthlyUSD)
  }

  func limit(of budget: Budget) -> UInt64? {
    switch budget {
    case .deviceDay: deviceDay
    case .deviceMonth: deviceMonth
    case .fleetMonth: fleetMonth
    }
  }
}

/// What a request is charged against the budgets once it ended (docs/spec/gateway.md, "Settlement"), fixed with its
/// end, the first end standing: the journal holds it to the request's reservation.
struct Settlement: Equatable, Sendable {
  enum Basis: String, Sendable {
    /// What the provider reported it used, priced.
    case usage
    /// The whole reservation: the gateway cannot know what the provider generated.
    case reservation
    /// Nothing: the provider's reply's head had an error status, whatever its end, or the request was never sent.
    case none
  }

  let basis: Basis
  /// With ``Basis/usage``, the usage priced, in millionths of a USD, rounded up; 0 otherwise.
  let amount: UInt64
  /// What the provider reported, when the reply reached its end and it was read.
  let usage: ReportedUsage?
  /// A model an attempt ran on that the route gives no price, when one did.
  let unpriced: String?

  /// The settlement of a request that ended `end`: one whose reply's head, `status`, was not 2xx is charged nothing
  /// whatever its end, since the provider generated nothing billable, and so are `credential_refused` and a request
  /// never handed to the transport, `dispatched`. A reply that came to its end with a 2xx status is charged its
  /// usage priced, or the reservation when that is unknown or unpriced. Any other end is charged the reservation.
  init(end: ModelRequestEnd, status: Int?, dispatched: Bool, charge: UsageCharge?) {
    let errorStatus = status.map { !(200..<300).contains($0) } ?? false
    var (basis, amount, usage, unpriced) = (Basis.reservation, UInt64(0), ReportedUsage?.none, String?.none)
    if errorStatus || end == .credentialRefused || !dispatched {
      basis = .none
    } else if end == .completed, case .priced(let priced, let reported)? = charge {
      (basis, amount, usage) = (.usage, priced, reported)
    } else if end == .completed, case .unpriced(let model, let reported)? = charge {
      (usage, unpriced) = (reported, model)
    }
    (self.basis, self.amount, self.usage, self.unpriced) = (basis, amount, usage, unpriced)
  }
}

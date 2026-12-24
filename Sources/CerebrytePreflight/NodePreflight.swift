import CerebryteQueue
import Logging

/// What a program printed on standard output, and the status it exited with.
public struct ProgramResult: Equatable, Sendable {
  public let status: Int32
  public let output: String

  public init(status: Int32, output: String) {
    self.status = status
    self.output = output
  }
}

/// What preflight reads of a Mac: its macOS version, whether it runs with administrator rights, and the programs
/// it runs to read the network time setting and measure the clock, each given as a path and its arguments,
/// answering nil when it could not be run to its end.
public struct PreflightSystem: Sendable {
  public let macOSVersion: @Sendable () -> MacOSVersion
  /// Whether systemsetup can read the settings: without administrator rights it is not run.
  public let isAdministrator: @Sendable () -> Bool
  public let run: @Sendable (_ program: String, _ arguments: [String]) async -> ProgramResult?

  public init(
    macOSVersion: @escaping @Sendable () -> MacOSVersion, isAdministrator: @escaping @Sendable () -> Bool,
    run: @escaping @Sendable (_ program: String, _ arguments: [String]) async -> ProgramResult?
  ) {
    self.macOSVersion = macOSVersion
    self.isAdministrator = isAdministrator
    self.run = run
  }
}

/// A node's preflight (docs/cli.md, "Node preflight"): the macOS version floor, whether network time is on, and the
/// clock's offset from a time server. It only reads: no setting is changed, and the clock is never set.
public enum NodePreflight {
  static let systemsetup = "/usr/sbin/systemsetup"
  static let sntp = "/usr/bin/sntp"
  /// Seconds sntp waits for each answer.
  static let sntpWaitSeconds = 2

  /// Runs every check on `system`, measuring the clock against `timeServer`, or without one against the server this
  /// Mac is set to use, or ``TimeServer/standard`` when that cannot be read. The offset is measured whatever the
  /// network time setting reads. `enrolling` names the executable whose `enroll` runs it, for the advice on a
  /// setting it cannot read.
  public static func run(
    on system: PreflightSystem, timeServer: TimeServer?, enrolling: String? = nil
  ) async -> PreflightReport {
    let version = MacOSVersionCheck(version: system.macOSVersion())
    let administrator = system.isAdministrator()
    let setting =
      administrator
      ? NetworkTimeSetting(systemsetup: await system.run(systemsetup, ["-getusingnetworktime"])?.output)
      : .needsAdministrator
    let networkTime = NetworkTimeCheck(setting: setting, enrolling: enrolling)
    let server: TimeServer
    let origin: TimeServerOrigin
    if let timeServer {
      (server, origin) = (timeServer, .option)
    } else if administrator,
      let configured = TimeServer.systemsetup(
        await system.run(systemsetup, ["-getnetworktimeserver"])?.output)
    {
      (server, origin) = (configured, .system)
    } else {
      (server, origin) = (.standard, .standard)
    }
    let answer = await system.run(sntp, ["-t", "\(sntpWaitSeconds)", server.host])
    let limits = ClockOffsetLimitSettings.defaults
    let clockOffset = ClockOffsetCheck(
      server: server, origin: origin,
      measurement: answer.flatMap { $0.status == 0 ? ClockOffsetMeasurement(sntp: $0.output) : nil },
      warnMilliseconds: limits.warnMilliseconds, refuseMilliseconds: limits.refuseMilliseconds)
    return PreflightReport(macOSVersion: version, networkTime: networkTime, clockOffset: clockOffset)
  }

  /// The checks `--accept-clock-risk` accepts the failure of: the clock's. A Mac below the version floor is never
  /// enrolled.
  public static let clockChecks: Set<PreflightCheckName> = [.networkTime, .clockOffset]

  /// Preflight before `executable`'s enrollment creates anything: writes the report with `write`, then refuses
  /// when a check failed, unless `acceptingClockRisk` and every failed check is a clock check. Then it logs
  /// `preflight_overridden`, a warning, and writes that it goes on.
  public static func beforeEnrolling(
    _ executable: String, on system: PreflightSystem, timeServer: TimeServer?, acceptingClockRisk: Bool,
    logger: Logger, write: (String) -> Void
  ) async throws(PreflightRefusal) {
    let report = await run(on: system, timeServer: timeServer, enrolling: executable)
    write(report.text)
    let failed = report.failed
    guard !failed.isEmpty else { return }
    let acceptable = failed.allSatisfy(clockChecks.contains)
    guard acceptingClockRisk, acceptable else {
      throw PreflightRefusal(failed: failed, overridable: acceptable)
    }
    let names = failed.map(\.rawValue)
    logger.warning(
      "preflight_overridden",
      metadata: ["checks": "\(names.joined(separator: ","))", "flag": "accept-clock-risk"])
    write("preflight failed (\(names.joined(separator: ", "))); going on as --accept-clock-risk asks\n")
  }
}

/// Why an enrollment stopped before anything was created: the checks that failed, and whether
/// `--accept-clock-risk` would have let them through.
public struct PreflightRefusal: Error, Equatable, CustomStringConvertible {
  public let failed: [PreflightCheckName]
  public let overridable: Bool

  public var description: String {
    let names = failed.map(\.rawValue).joined(separator: ", ")
    let remedy =
      overridable
      ? """
      fix the clock (docs/deployment.md, "Time sync"), or pass --accept-clock-risk to enroll with a clock the \
      coordinator may refuse work for
      """
      : "this Mac needs macOS \(MacOSVersionCheck.minimumMajorVersion) or later"
    return "preflight failed (\(names)), so nothing was created: \(remedy)"
  }
}

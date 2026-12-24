import CerebrytePreflight
import Synchronization

/// A Mac as a preflight test makes it: its macOS version and what each program answers. It records every program
/// run, and never runs one, so no test reads a setting or touches the network.
public final class PreflightMac: Sendable {
  public static let systemsetup = "/usr/sbin/systemsetup"
  public static let sntp = "/usr/bin/sntp"
  public static let administratorRefusal = "You need administrator access to run this tool... exiting!\n"

  public let version: MacOSVersion
  public let administrator: Bool
  private let answers: [String: [String: ProgramResult]]
  private let runs = Mutex<[[String]]>([])

  /// `administrator` is whether preflight runs with administrator rights, `networkTime` what
  /// `systemsetup -getusingnetworktime` prints, `timeServer` what `-getnetworktimeserver` prints, and `sntp` what
  /// sntp answers; nil for a program that cannot be run.
  public init(
    version: MacOSVersion = MacOSVersion(major: 26, minor: 1, patch: 0), administrator: Bool = true,
    networkTime: String? = "Network Time: On\n",
    timeServer: String? = "Network Time Server: time.example.org\n",
    sntp: ProgramResult? = ProgramResult(
      status: 0, output: "+0.000581 +/- 0.059368 time.example.org 192.0.2.1\n")
  ) {
    self.version = version
    self.administrator = administrator
    var systemsetup: [String: ProgramResult] = [:]
    systemsetup["-getusingnetworktime"] = networkTime.map { ProgramResult(status: 0, output: $0) }
    systemsetup["-getnetworktimeserver"] = timeServer.map { ProgramResult(status: 0, output: $0) }
    answers = [Self.systemsetup: systemsetup, Self.sntp: sntp.map { ["": $0] } ?? [:]]
  }

  /// A Mac whose sntp measures `offset` milliseconds, as sntp prints it (the server's clock less this Mac's), give
  /// or take `bound`.
  public convenience init(sntpOffsetMilliseconds offset: Int64, boundMilliseconds bound: Int64 = 50) {
    self.init(
      sntp: ProgramResult(
        status: 0, output: "\(Self.seconds(offset)) +/- \(Self.seconds(bound)) time.example.org 192.0.2.1\n"))
  }

  public var system: PreflightSystem {
    PreflightSystem(
      macOSVersion: { self.version }, isAdministrator: { self.administrator },
      run: { program, arguments in self.run(program, arguments) })
  }

  /// Each program run, as its path and then its arguments, in order.
  public var ran: [[String]] { runs.withLock { $0 } }

  private func run(_ program: String, _ arguments: [String]) -> ProgramResult? {
    runs.withLock { $0.append([program] + arguments) }
    let byArgument = answers[program] ?? [:]
    return program == Self.sntp ? byArgument[""] : arguments.first.flatMap { byArgument[$0] }
  }

  /// Milliseconds as sntp prints seconds: a sign and six decimals.
  private static func seconds(_ milliseconds: Int64) -> String {
    let sign = milliseconds < 0 ? "-" : "+"
    let magnitude = milliseconds.magnitude
    let fraction = String(magnitude % 1_000 * 1_000)
    return "\(sign)\(magnitude / 1_000).\(String(repeating: "0", count: 6 - fraction.count))\(fraction)"
  }
}

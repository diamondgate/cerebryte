import CerebrytePreflight
import CerebryteTestSupport
import Foundation
import Testing

// A node's preflight (docs/cli.md, "Node preflight"): the macOS version floor, network time and the clock's offset
// from a time source, each read through a fake Mac, so no test runs a program, reads a setting or touches the
// network.

// MARK: - the macOS version floor

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (MacOSVersion(major: 26, minor: 0, patch: 0), PreflightStatus.pass),
    (MacOSVersion(major: 27, minor: 2, patch: 1), .pass),
    (MacOSVersion(major: 25, minor: 9, patch: 9), .fail),
  ])
func theMacOSVersionPassesFrom26(version: MacOSVersion, status: PreflightStatus) async {
  let report = await NodePreflight.run(on: PreflightMac(version: version).system, timeServer: nil)
  #expect(report.macOSVersion.status == status)
  #expect(report.macOSVersion.message.contains("\(version)"))
  #expect((report.status == .fail) == (status == .fail))
}

// MARK: - network time

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("Network Time: On\n", NetworkTimeSetting.on, PreflightStatus.pass),
    ("Network Time: Off\n", .off, .fail),
    (PreflightMac.administratorRefusal, .needsAdministrator, .unknown),
    ("Network Time: Sometimes\n", .unreadable, .unknown),
    ("", .unreadable, .unknown),
  ])
func networkTimeIsReadFromSystemsetup(output: String, setting: NetworkTimeSetting, status: PreflightStatus)
  async
{
  let report = await NodePreflight.run(on: PreflightMac(networkTime: output).system, timeServer: nil)
  #expect(report.networkTime.setting == setting)
  #expect(report.networkTime.status == status)
}

@Test(.timeLimit(.minutes(1))) func networkTimeIsUnknownWhenSystemsetupCannotRun() async {
  let report = await NodePreflight.run(on: PreflightMac(networkTime: nil).system, timeServer: nil)
  #expect(report.networkTime.setting == .unreadable)
  #expect(report.networkTime.status == .unknown)
}

/// Without administrator rights systemsetup is not run: the setting is unknown, neither passed nor failed, the
/// clock is measured against the default server, and measured all the same.
@Test(.timeLimit(.minutes(1))) func withoutAdministratorRightsNetworkTimeIsUnknownAndTheOffsetStillRuns()
  async
{
  let mac = PreflightMac(administrator: false)
  let report = await NodePreflight.run(on: mac.system, timeServer: nil)
  #expect(report.networkTime.setting == .needsAdministrator)
  #expect(report.networkTime.status == .unknown)
  #expect(report.networkTime.message.contains("rerun with sudo"))
  #expect(report.status == .unknown)
  #expect(report.exitCode == 0)
  #expect(report.clockOffset.origin == .standard)
  #expect(report.clockOffset.measurement != nil)
  #expect(report.clockOffset.status == .pass)
  #expect(mac.ran == [[PreflightMac.sntp, "-t", "2", "time.apple.com"]])
}

/// Within `enroll`, which never has the rights, the advice is to check the setting with `preflight` under sudo,
/// never to rerun `enroll` so.
@Test(.timeLimit(.minutes(1))) func withinEnrollTheAdviceIsToCheckWithPreflightUnderSudo() async {
  let report = await NodePreflight.run(
    on: PreflightMac(administrator: false).system, timeServer: nil, enrolling: "cerebryte-worker")
  #expect(report.networkTime.message.contains("check it with `sudo cerebryte-worker preflight`"))
  #expect(!report.networkTime.message.contains("rerun"))
}

// MARK: - the clock offset

/// The offset is judged against the coordinator's limits, as their defaults: within the warn limit passes, beyond
/// it warns, and certainly beyond the refuse limit fails, either way. sntp prints the server's clock less this
/// Mac's, so each offset is this Mac's the other way.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (Int64(0), Int64(50), PreflightStatus.pass),
    (warnMilliseconds - 100, 50, .pass),
    (warnMilliseconds + 100, 50, .warn),
    (-(warnMilliseconds + 100), 50, .warn),
    (refuseMilliseconds - 100, 50, .warn),
    (refuseMilliseconds + 100, 50, .fail),
    (-(refuseMilliseconds + 100), 50, .fail),
  ])
func theOffsetIsJudgedAgainstTheCoordinatorsLimits(offset: Int64, bound: Int64, status: PreflightStatus) async
{
  let report = await NodePreflight.run(
    on: PreflightMac(sntpOffsetMilliseconds: offset, boundMilliseconds: bound).system, timeServer: nil)
  #expect(report.clockOffset.status == status)
  #expect(report.clockOffset.measurement?.offsetMicroseconds == -offset * 1_000)
  #expect(report.clockOffset.measurement?.boundMicroseconds == bound * 1_000)
  #expect(report.clockOffset.warnMilliseconds == warnMilliseconds)
  #expect(report.clockOffset.refuseMilliseconds == refuseMilliseconds)
  #expect((report.exitCode == 1) == (status == .fail))
}

/// An offset only possibly past a limit, its bounds either side of it, is not taken as certainly past it: it
/// warns, as one past the warn limit does, and fails only once certainly past the refuse limit, or with bounds too
/// wide to show it within.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (warnMilliseconds, Int64(200), PreflightStatus.warn),
    (refuseMilliseconds, 200, .warn),
    (Int64(0), refuseMilliseconds + 1, .fail),
  ])
func anOffsetOnlyPossiblyPastALimitWarns(offset: Int64, bound: Int64, status: PreflightStatus) async {
  let report = await NodePreflight.run(
    on: PreflightMac(sntpOffsetMilliseconds: offset, boundMilliseconds: bound).system, timeServer: nil)
  #expect(report.clockOffset.status == status)
}

/// A source that cannot be reached, or an answer not understood, warns: the offset is not known.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ProgramResult(status: 69, output: ""),
    ProgramResult(status: 0, output: "sntp: Exchange failed: Timeout\n"),
    ProgramResult(status: 0, output: "+0.000581 time.example.org 192.0.2.1\n"),
    ProgramResult(status: 0, output: "+0.000581 +/- -0.059368 time.example.org 192.0.2.1\n"),
    ProgramResult(status: 0, output: "+99999999999999.000000 +/- 0.059368 time.example.org 192.0.2.1\n"),
    nil,
  ])
func aSourceThatCannotBeReachedWarns(answer: ProgramResult?) async {
  let report = await NodePreflight.run(on: PreflightMac(sntp: answer).system, timeServer: nil)
  #expect(report.clockOffset.measurement == nil)
  #expect(report.clockOffset.status == .warn)
  #expect(report.clockOffset.message.contains("no answer"))
  #expect(report.exitCode == 0)
}

// MARK: - the time source

@Test(.timeLimit(.minutes(1))) func theTimeServerGivenIsMeasuredAgainst() async throws {
  let given = try #require(TimeServer("192.0.2.123"))
  let mac = PreflightMac()
  let report = await NodePreflight.run(on: mac.system, timeServer: given)
  #expect(report.clockOffset.server == given)
  #expect(report.clockOffset.origin == .option)
  #expect(mac.ran.last == [PreflightMac.sntp, "-t", "2", "192.0.2.123"])
}

@Test(.timeLimit(.minutes(1))) func withoutOneTheSystemsTimeServerIsMeasuredAgainst() async {
  let mac = PreflightMac(timeServer: "Network Time Server: time.example.org\n")
  let report = await NodePreflight.run(on: mac.system, timeServer: nil)
  #expect(report.clockOffset.server.host == "time.example.org")
  #expect(report.clockOffset.origin == .system)
  #expect(mac.ran.last == [PreflightMac.sntp, "-t", "2", "time.example.org"])
}

/// The system's server unread, without administrator rights, or not a host name or an address, such as one sntp
/// would take for an option: time.apple.com, the default.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    PreflightMac.administratorRefusal, "Network Time Server: -S\n",
    "Network Time Server: \n", "", "Network Time Server: time.example.org;reboot\n",
  ])
func anUnreadableSystemTimeServerFallsBackToTheDefault(output: String) async {
  let mac = PreflightMac(timeServer: output)
  let report = await NodePreflight.run(on: mac.system, timeServer: nil)
  #expect(report.clockOffset.server == .standard)
  #expect(report.clockOffset.server.host == "time.apple.com")
  #expect(report.clockOffset.origin == .standard)
  #expect(mac.ran.last == [PreflightMac.sntp, "-t", "2", "time.apple.com"])
}

/// Each program is given only the arguments that read: never one that sets the clock or a setting.
@Test(.timeLimit(.minutes(1))) func preflightOnlyReads() async throws {
  let mac = PreflightMac()
  _ = await NodePreflight.run(on: mac.system, timeServer: nil)
  #expect(
    mac.ran == [
      [PreflightMac.systemsetup, "-getusingnetworktime"],
      [PreflightMac.systemsetup, "-getnetworktimeserver"],
      [PreflightMac.sntp, "-t", "2", "time.example.org"],
    ])
  let given = PreflightMac()
  let server = try #require(TimeServer("time.example.net"))
  _ = await NodePreflight.run(on: given.system, timeServer: server)
  #expect(
    given.ran == [
      [PreflightMac.systemsetup, "-getusingnetworktime"], [PreflightMac.sntp, "-t", "2", "time.example.net"],
    ])
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: ["time.apple.com", "ntp-1.example.org", "192.0.2.1", "2001:db8::1", "::1", "localhost"])
func aHostNameOrAnAddressIsATimeServer(text: String) throws {
  #expect(try #require(TimeServer(text)).host == text)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "", "-S", "-s", "--", "-t", "time apple.com", "time.apple.com\n", "time.apple.com;reboot", "$(reboot)",
    "time.apple.com/", String(repeating: "a", count: 254),
  ])
func anythingElseIsNoTimeServer(text: String) {
  #expect(TimeServer(text) == nil)
}

// MARK: - the report

/// The report's status is its most severe check's: fail, then warn, then unknown, then pass. Only a failure
/// exits non-zero.
@Test(.timeLimit(.minutes(1))) func theReportsStatusIsItsMostSevereChecks() async {
  let pass = await NodePreflight.run(on: PreflightMac().system, timeServer: nil)
  #expect(pass.status == .pass)
  #expect(pass.exitCode == 0)
  #expect(pass.failed.isEmpty)
  let unknown = await NodePreflight.run(on: PreflightMac(networkTime: "").system, timeServer: nil)
  #expect(unknown.status == .unknown)
  #expect(unknown.exitCode == 0)
  let warn = await NodePreflight.run(
    on: PreflightMac(networkTime: "", timeServer: nil, sntp: ProgramResult(status: 69, output: "")).system,
    timeServer: nil)
  #expect(warn.status == .warn)
  #expect(warn.exitCode == 0)
  let fail = await NodePreflight.run(
    on: PreflightMac(networkTime: "Network Time: Off\n", sntp: ProgramResult(status: 69, output: "")).system,
    timeServer: nil)
  #expect(fail.status == .fail)
  #expect(fail.exitCode == 1)
  #expect(fail.failed == [.networkTime])
}

@Test(.timeLimit(.minutes(1))) func theTextNamesEachCheckItsStatusAndTheReportsStatus() async {
  let report = await NodePreflight.run(
    on: PreflightMac(networkTime: "Network Time: Off\n").system, timeServer: nil)
  let lines = report.text.split(separator: "\n").map(String.init)
  #expect(lines.count == 4)
  #expect(lines[0].hasPrefix("macos_version: pass: macOS 26.1.0"))
  #expect(lines[1].hasPrefix("network_time: fail: "))
  #expect(lines[2].hasPrefix("clock_offset: pass: this Mac's clock is -0.581 ms from time.example.org's"))
  #expect(lines[2].contains("give or take 59.368 ms"))
  #expect(lines[3] == "preflight: fail (network_time)")
}

/// The JSON report's schema (docs/cli.md, "Node preflight"): every key always present, null where it has no
/// value, and nothing else.
@Test(.timeLimit(.minutes(1))) func theJSONReportKeepsItsSchema() async throws {
  let report = await NodePreflight.run(
    on: PreflightMac(networkTime: PreflightMac.administratorRefusal).system,
    timeServer: nil)
  let document = try #require(
    try JSONSerialization.jsonObject(with: Data(try report.json().utf8)) as? [String: Any])
  #expect(Set(document.keys) == ["schema_version", "status", "checks"])
  #expect(document["schema_version"] as? Int == 1)
  #expect(document["status"] as? String == "unknown")
  let checks = try #require(document["checks"] as? [[String: Any]])
  #expect(checks.map { $0["name"] as? String } == ["macos_version", "network_time", "clock_offset"])
  #expect(checks.map { $0["status"] as? String } == ["pass", "unknown", "pass"])
  #expect(
    Set(checks[0].keys) == ["name", "status", "message", "version", "minimum_major_version"])
  #expect(checks[0]["version"] as? String == "26.1.0")
  #expect(checks[0]["minimum_major_version"] as? Int == 26)
  #expect(Set(checks[1].keys) == ["name", "status", "message", "setting"])
  #expect(checks[1]["setting"] is NSNull)
  #expect(
    Set(checks[2].keys) == [
      "name", "status", "message", "source", "source_from", "offset_microseconds", "bound_microseconds",
      "warn_milliseconds", "refuse_milliseconds",
    ])
  #expect(checks[2]["source"] as? String == "time.example.org")
  #expect(checks[2]["source_from"] as? String == "system")
  #expect(checks[2]["offset_microseconds"] as? Int == -581)
  #expect(checks[2]["bound_microseconds"] as? Int == 59_368)
  #expect(checks[2]["warn_milliseconds"] as? Int64 == warnMilliseconds)
  #expect(checks[2]["refuse_milliseconds"] as? Int64 == refuseMilliseconds)
}

@Test(.timeLimit(.minutes(1))) func theJSONReportGivesNullForWhatWasNotMeasured() async throws {
  let report = await NodePreflight.run(
    on: PreflightMac(
      networkTime: "Network Time: Off\n", timeServer: "", sntp: ProgramResult(status: 69, output: "")
    ).system, timeServer: nil)
  let document = try #require(
    try JSONSerialization.jsonObject(with: Data(try report.json().utf8)) as? [String: Any])
  #expect(document["status"] as? String == "fail")
  let checks = try #require(document["checks"] as? [[String: Any]])
  #expect(checks[1]["setting"] as? String == "off")
  #expect(checks[2]["status"] as? String == "warn")
  #expect(checks[2]["source"] as? String == "time.apple.com")
  #expect(checks[2]["source_from"] as? String == "default")
  #expect(checks[2]["offset_microseconds"] is NSNull)
  #expect(checks[2]["bound_microseconds"] is NSNull)
}

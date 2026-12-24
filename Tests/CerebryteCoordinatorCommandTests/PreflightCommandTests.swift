import ArgumentParser
import CerebryteDeviceEnrollment
import CerebrytePreflight
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import cerebryte_coordinator

// `cerebryte-coordinator preflight`, and the preflight `enroll` runs first (docs/cli.md, "Node preflight"), each on a fake Mac:
// no test runs a program, reads a setting or touches the network.

/// Text a command printed, or wrote on standard error.
private final class Printed: Sendable {
  private let text = Mutex("")
  var all: String { text.withLock { $0 } }
  func write(_ more: String) { text.withLock { $0 += more } }
}

private let networkTimeOff = PreflightMac(networkTime: "Network Time: Off\n")

@Test(.timeLimit(.minutes(1))) func preflightIsASubcommand() {
  #expect(CoordinatorCommand.configuration.subcommands.contains { $0 == Preflight.self })
}

/// The report as text, or as JSON with --json, and exit code 1 only when a check fails: not when one warns or is
/// unknown.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (PreflightMac(), Int32?.none), (PreflightMac(administrator: false), nil),
    (PreflightMac(sntp: ProgramResult(status: 69, output: "")), nil), (networkTimeOff, Int32(1)),
  ])
func preflightPrintsTheReportAndExitsOneOnlyWhenACheckFails(mac: PreflightMac, exitCode: Int32?) async throws
{
  let report = await NodePreflight.run(on: mac.system, timeServer: nil)
  for json in [false, true] {
    let printed = Printed()
    var thrown: Int32?
    do {
      try await Preflight.parse(json ? ["--json"] : []).run(on: mac.system, print: printed.write)
    } catch let error as ExitCode {
      thrown = error.rawValue
    }
    #expect(thrown == exitCode)
    #expect(printed.all == (json ? try report.json() + "\n" : report.text))
  }
}

@Test(.timeLimit(.minutes(1))) func preflightMeasuresAgainstTheTimeServerGiven() async throws {
  let mac = PreflightMac()
  try await Preflight.parse(["--time-server", "192.0.2.123"]).run(on: mac.system, print: { _ in })
  #expect(mac.ran.last == [PreflightMac.sntp, "-t", "2", "192.0.2.123"])
}

/// A bundle for a throwaway development fleet, handed to `enroll` on the command line with `--wait-seconds 1`.
private func enrollArguments(_ directory: TemporaryDirectory) throws -> [String] {
  let bundle = try EnrollmentScene(fleet: try Fleet(trust: .development)).issue().bundle.line
  return [
    "--state-dir", directory.path, "--bundle", bundle, "--node-id", "coordinator-1", "--wait-seconds", "1",
  ]
}

/// A time server that is not a host name or an address is refused by name, quoting nothing, as the executable
/// shows its refusals, before any program runs.
@Test(.timeLimit(.minutes(1)), arguments: ["-S", "time apple.com", "time.example.org;reboot"])
func aTimeServerThatIsNotAHostOrAnAddressIsRefused(text: String) throws {
  let directory = try TemporaryDirectory()
  for arguments in [["preflight"], ["enroll"] + (try enrollArguments(directory))] {
    let given = arguments + ["--time-server=\(text)"]
    #expect {
      try CoordinatorCommand.parseAsRoot(given)
    } throws: { error in
      let shown = CoordinatorCommand.fullMessage(for: error, quotingNothingOf: given)
      return shown.hasPrefix("Error: \(PreflightHelp.timeServerRefused)") && !shown.contains(text)
    }
  }
}

/// A failed check stops `enroll` before the bundle is read, with nothing created in the state directory, and
/// nothing logged.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    networkTimeOff,
    PreflightMac(sntpOffsetMilliseconds: ClockOffsetLimitSettings.defaults.refuseMilliseconds + 1_000),
  ])
func enrollRunsPreflightFirstAndAFailureCreatesNothing(mac: PreflightMac) async throws {
  let directory = try TemporaryDirectory()
  let enroll = try Enroll.parse(try enrollArguments(directory))
  let log = CapturedLog()
  let written = Printed()
  await #expect(throws: PreflightRefusal.self) {
    try await enroll.run(preflight: mac.system, logger: log.logger, standardError: written.write)
  }
  #expect(try contents(ofDirectory: directory.path).isEmpty)
  #expect(mac.ran.contains { $0.first == PreflightMac.sntp })
  #expect(written.all.contains("preflight: fail"))
  #expect(log.all.isEmpty)
}

/// Once preflight passes, or leaves network time unknown, as `enroll` without administrator rights always does,
/// or fails only in a clock check `--accept-clock-risk` accepts, which is logged and said, `enroll` hands the bundle
/// over; with no service on the directory to take it up, it stops waiting. The setting unread, it says to check
/// it with `preflight` under sudo, not to rerun `enroll` so.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(PreflightMac(), false), (PreflightMac(administrator: false), false), (networkTimeOff, true)])
func enrollHandsTheBundleOverOncePreflightLetsIt(mac: PreflightMac, overridden: Bool) async throws {
  let directory = try TemporaryDirectory()
  let enroll = try Enroll.parse(try enrollArguments(directory) + (overridden ? ["--accept-clock-risk"] : []))
  let log = CapturedLog()
  let written = Printed()
  await #expect(throws: EnrollError.notTakenUp) {
    try await enroll.run(preflight: mac.system, logger: log.logger, standardError: written.write)
  }
  #expect(try contents(ofDirectory: directory.path).keys.contains(EnrollmentFiles.handoffName))
  #expect(log.messages == (overridden ? ["preflight_overridden"] : []))
  #expect(written.all.contains("going on as --accept-clock-risk asks") == overridden)
  #expect(written.all.contains("check it with `sudo cerebryte-coordinator preflight`") == !mac.administrator)
  #expect(!written.all.contains("rerun with sudo"))
}

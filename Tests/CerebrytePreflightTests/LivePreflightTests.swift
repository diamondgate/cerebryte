#if os(macOS)
  import CerebrytePreflight
  import Foundation
  import Testing

  extension Tag {
    /// Reaches a real outside service: sntp queries a time server. Opt in with
    /// `CEREBRYTE_LIVE_PREFLIGHT_TESTS=1`; never run in CI.
    @Tag static var live: Self
  }

  /// The real programs on this Mac, read-only: systemsetup reads the setting when run as root, and sntp queries a
  /// time server over the network, so it is off by default. Opt in with `CEREBRYTE_LIVE_PREFLIGHT_TESTS=1`; never run in CI.
  @Test(
    .timeLimit(.minutes(1)), .tags(.live),
    .enabled(
      if: ProcessInfo.processInfo.environment["CEREBRYTE_LIVE_PREFLIGHT_TESTS"] == "1",
      "needs CEREBRYTE_LIVE_PREFLIGHT_TESTS=1 and the network"))
  func preflightReadsThisMac() async {
    let report = await NodePreflight.run(on: .machine, timeServer: nil)
    #expect(report.macOSVersion.status == .pass)
    let readable = report.networkTime.setting == .on || report.networkTime.setting == .off
    #expect(readable == (geteuid() == 0), "\(report.text)")
    #expect(report.clockOffset.measurement != nil, "\(report.text)")
  }
#endif

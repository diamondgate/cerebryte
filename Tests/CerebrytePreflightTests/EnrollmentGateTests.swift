import CerebrytePreflight
import CerebryteTestSupport
import Testing

// Preflight before an enrollment creates anything: a failure stops it unless every failed check is a clock check
// and the override is given, which is then logged and said.

private func gate(_ mac: PreflightMac, acceptingClockRisk: Bool) async -> (
  refusal: PreflightRefusal?, log: CapturedLog, written: String
) {
  let log = CapturedLog()
  let written = Written()
  do throws(PreflightRefusal) {
    try await NodePreflight.beforeEnrolling(
      on: mac.system, timeServer: nil, acceptingClockRisk: acceptingClockRisk, logger: log.logger,
      write: written.write)
    return (nil, log, written.all)
  } catch {
    return (error, log, written.all)
  }
}

private let networkTimeOff = PreflightMac(networkTime: "Network Time: Off\n")
private let clockOffsetRefused = PreflightMac(sntpOffsetMilliseconds: refuseMilliseconds + 1_000)

@Test(.timeLimit(.minutes(1)), arguments: [networkTimeOff, clockOffsetRefused])
func aFailedClockCheckStopsEnrollment(mac: PreflightMac) async throws {
  let gated = await gate(mac, acceptingClockRisk: false)
  let refusal = try #require(gated.refusal)
  #expect(refusal.failed == [mac === networkTimeOff ? .networkTime : .clockOffset])
  #expect(refusal.description.contains("nothing was created"))
  #expect(refusal.description.contains("--accept-clock-risk"))
  #expect(gated.written.contains("preflight: fail"))
  #expect(gated.log.all.isEmpty)
}

@Test(.timeLimit(.minutes(1)), arguments: [networkTimeOff, clockOffsetRefused])
func theOverrideLetsAFailedClockCheckThroughLoggedAndSaid(mac: PreflightMac) async throws {
  let gated = await gate(mac, acceptingClockRisk: true)
  #expect(gated.refusal == nil)
  let failed = mac === networkTimeOff ? "network_time" : "clock_offset"
  #expect(gated.log.all.count == 1)
  let entry = try #require(gated.log.all.first)
  #expect(entry.level == .warning)
  #expect(entry.message == "preflight_overridden")
  #expect(entry.metadata["checks"] == "\(failed)")
  #expect(entry.metadata["flag"] == "accept-clock-risk")
  #expect(gated.written.contains("preflight: fail (\(failed))"))
  #expect(gated.written.contains("going on as --accept-clock-risk asks"))
}

/// The override accepts the clock's risks only: a Mac below the version floor is refused with it too.
@Test(.timeLimit(.minutes(1))) func theOverrideDoesNotAcceptAMacBelowTheVersionFloor() async throws {
  let old = PreflightMac(
    version: MacOSVersion(major: 25, minor: 0, patch: 0), networkTime: "Network Time: Off\n")
  let gated = await gate(old, acceptingClockRisk: true)
  let refusal = try #require(gated.refusal)
  #expect(refusal.failed == [.macOSVersion, .networkTime])
  #expect(!refusal.description.contains("--accept-clock-risk"))
  #expect(gated.log.all.isEmpty)
}

/// What only warns, or is unknown, does not stop enrollment, and there is nothing to override.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    PreflightMac(), PreflightMac(networkTime: PreflightMac.administratorRefusal),
    PreflightMac(sntp: ProgramResult(status: 69, output: "")),
    PreflightMac(sntpOffsetMilliseconds: warnMilliseconds + 100),
  ])
func whatOnlyWarnsOrIsUnknownDoesNotStopEnrollment(mac: PreflightMac) async {
  for accepting in [false, true] {
    let gated = await gate(mac, acceptingClockRisk: accepting)
    #expect(gated.refusal == nil)
    #expect(gated.log.all.isEmpty)
    #expect(!gated.written.contains("--accept-clock-risk"))
    #expect(gated.written.contains("clock_offset: "))
  }
}

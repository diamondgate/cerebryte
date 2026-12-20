import CerebryteCore
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func versionIsSemVer() {
  let pattern = /^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$/
  #expect(CerebryteVersion.current.wholeMatch(of: pattern) != nil)
}

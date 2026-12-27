import CerebryteProtocol
import Foundation
import Testing

// Roster limit vectors (spec/vectors/roster-limits.json): roster.json's shape and verifier, for rosters too large to
// keep beside roster.json's. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

enum RosterLimitVectorFile {
  static let url = vectorURL("roster-limits.json")
}

@Test(.timeLimit(.minutes(1))) func rosterLimitVectorsVerifyAsSpecified() throws {
  #expect(try RosterVectorFile.load(from: RosterLimitVectorFile.url).mismatches() == [])
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeRosterLimitVectors() throws {
  try writeVectors(try RosterVectorGenerator().limitFile(), to: RosterLimitVectorFile.url)
}

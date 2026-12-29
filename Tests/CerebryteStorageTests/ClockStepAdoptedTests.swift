import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteStorage

/// Each row of `database`'s event log as "event seconds high_water from to", leaving out what it does not have.
private func adoptionRows(of database: Database) throws -> [String] {
  try database.withConnection { connection in
    try connection.rows(
      "SELECT event, seconds, high_water, from_state, to_state FROM clock_events ORDER BY sequence"
    ) { row in
      [
        try row.text(0), try row.optionalInteger(1).map(String.init), String(try row.integer(2)),
        try row.optionalText(3), try row.optionalText(4),
      ].compactMap { $0 }.joined(separator: " ")
    }
  }
}

/// A forward step past the limit, held for the settle, is adopted with its size: a `step_adopted` row whose
/// `seconds` is how far the mark jumped at the adoption, then the change back to `ok`.
@Test(.timeLimit(.minutes(1))) func anAdoptedStepIsRecordedWithTheMarksJump() throws {
  let directory = try TemporaryDirectory()
  let node = try GuardedNode(
    in: directory, system: ManualClock(Fleet.start), settings: clockSettings(limit: 5, settle: 120))
  node.pass(10)
  node.step(1000)
  node.pass(119)
  _ = try node.clockGuard.flush()
  let held = try #require(try node.storedMark()).highWater
  node.pass(1)
  #expect(node.state == .ok)
  _ = try node.clockGuard.flush()
  let adopted = try #require(try node.storedMark()).highWater

  #expect(adopted - held == 1001)
  #expect(
    try adoptionRows(of: node.database).suffix(2) == [
      "step_adopted \(adopted - held) \(adopted)", "state_changed 0 \(adopted) unconfirmed ok",
    ])
}

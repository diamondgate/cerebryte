import CerebryteStorage
import CerebryteTestSupport
import Testing

@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1))) func theCoordinatorSchemaIsAsShipped() throws {
  let database = try inMemoryCoordinatorDatabase()
  let schema = try database.withConnection { connection in
    try connection.rows(
      "SELECT type || ' ' || name FROM sqlite_schema WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
    ) { try $0.text(0) }
  }
  #expect(
    schema == [
      "index attempts_by_node", "index attempts_one_live_per_job", "index jobs_by_state",
      "index jobs_by_submission",
      "index jobs_by_submitter", "index replay_entries_by_retain_until",
      "table attempts", "table development_key_acceptances", "table job_events", "table job_refusals",
      "table jobs", "table node_events", "table nodes", "table replay_entries", "table schema_migrations",
      "trigger attempts_ended_are_final", "trigger development_key_acceptances_no_delete",
      "trigger development_key_acceptances_no_update", "trigger job_events_no_delete",
      "trigger job_events_no_update", "trigger jobs_terminal_states_are_final",
      "trigger node_events_no_delete",
      "trigger node_events_no_update",
    ])
}

@Test(.timeLimit(.minutes(1))) func theNodeAndDevelopmentKeyLogsAreAppendOnly() async throws {
  let harness = try Harness()
  let theirs = try await harness.running(on: Fleet.otherMac)
  try await harness.heartbeat(
    Fleet.mac, running: [AttemptReference(jobID: theirs.jobID, attempt: theirs.attempt)])
  #expect(try harness.scalar("SELECT count(*) FROM node_events") == 1)
  #expect(try harness.scalar("SELECT count(*) FROM development_key_acceptances") > 0)
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE node_events SET at = 0") }, { try $0.run("DELETE FROM node_events") },
    { try $0.run("UPDATE development_key_acceptances SET at = 0") },
    { try $0.run("DELETE FROM development_key_acceptances") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
}

@Test(.timeLimit(.minutes(1))) func anEndedAttemptChangesOnlyToTakeALateResultWhenLost() async throws {
  let harness = try Harness()
  _ = try await harness.running()
  try await harness.sweep(after: 181)
  let refused: [(Connection) throws -> Void] = [
    { try $0.run("UPDATE attempts SET state = 'running'") },
    { try $0.run("UPDATE attempts SET result_object = x'00', ended_at = 1") },
  ]
  for change in refused {
    #expect(throws: (any Error).self) { try harness.database.withConnection(change) }
  }
  try harness.database.withConnection { try $0.run("UPDATE attempts SET result_object = x'00'") }
  #expect(throws: (any Error).self) {
    try harness.database.withConnection { try $0.run("UPDATE attempts SET result_object = x'01'") }
  }
}

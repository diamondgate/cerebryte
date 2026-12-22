import CerebryteCoordinator
import CerebryteProtocol
import CerebryteQueue
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteAgent
@testable import cerebryte

private func invocations(
  _ scene: CommandScene, at coordinator: String,
  configure: (inout cerebryte.Environment) -> Void = { _ in }
) throws -> ToolInvocations {
  let options = try GlobalOptions.parse(
    ["--state-directory", scene.state.path, "--coordinator", coordinator])
  var environment = scene.environment(TestTerminal())
  configure(&environment)
  return ToolInvocations(
    global: options, environment: environment, logger: scene.log.logger,
    // The scene's short wait: an open behind one waiting for a lock waits too.
    stateLockWaitMilliseconds: 100)
}

private func changeTools(
  _ scene: CommandScene, at coordinator: String,
  configure: (inout cerebryte.Environment) -> Void = { _ in }
) throws -> [Tool] {
  ChangeTools.all(try invocations(scene, at: coordinator, configure: configure))
}

/// Runs tool `name` as a conversation does: the input is checked against the definition first.
private func run(_ tools: [Tool], _ name: String, _ input: [String: JSONValue] = [:]) async throws
  -> ToolOutcome
{
  let tool = try #require(tools.first { $0.definition.name == name })
  if case .failure(let problem) = tool.definition.validate(.object(input)) {
    Issue.record("invalid input: \(problem.message)")
  }
  return await tool.handler.run(.object(input))
}

private func value(_ outcome: ToolOutcome) throws -> JSONValue {
  guard case .result(let value, let untrusted) = outcome else {
    Issue.record("not a result: \(outcome)")
    throw SceneError.noOffer
  }
  #expect(untrusted.isEmpty)
  return value
}

private func text(_ value: JSONValue?) -> String? {
  guard case .string(let text) = value else { return nil }
  return text
}

private func submitted(_ scene: CommandScene, at coordinator: String) async throws -> String {
  let ran = await scene.run(["submit"], at: coordinator)
  return try jobID(in: ran.output)
}

private func state(of jobID: String, in scene: CommandScene) async throws -> JobState {
  try await scene.queue.job(jobID, for: CommandScene.client).state
}

private func recordedJobs(_ scene: CommandScene) async throws -> [JobRecord] {
  try await scene.queue.jobs(for: CommandScene.client, state: nil, band: nil, limit: 100, cursor: nil).jobs
}

/// Cancels the task that is about to send a signed change.
private let interruptBeforeSending: @Sendable () -> Void = {
  withUnsafeCurrentTask { $0?.cancel() }
}

@Test(.timeLimit(.minutes(1)))
func definitionsAreSignedChanges() async throws {
  let scene = try await CommandScene()
  let tools = try changeTools(scene, at: "http://127.0.0.1:1")
  #expect(tools.map(\.definition.name) == ["submitDiagnostic", "cancelJob"])
  #expect(tools.allSatisfy { $0.definition.effect == .signedChange })
  #expect(tools.map(\.definition.touchPossible) == [true, false])
  let submit = try #require(tools.first).definition
  #expect(
    submit.parameters.map(\.name)
      == ["run_seconds", "exit_code", "max_runtime_seconds", "memory_bytes", "retry_safety", "band"])
  #expect(submit.parameters.allSatisfy { !$0.required })
  let largest = Int((1 << 53) - 1 as Int64)
  #expect(
    submit.parameters.map(\.kind) == [
      .integer(min: 0, max: 86_400), .integer(min: 0, max: 255), .integer(min: 1, max: largest),
      .integer(min: 1, max: largest), .enumeration(["idempotent", "side_effects", "checkpointed"]),
      .enumeration(["interactive", "ci", "batch", "background"]),
    ])
}

@Test(.timeLimit(.minutes(1)))
func submitDiagnosticSubmits() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let answer = try value(
      await run(try changeTools(scene, at: coordinator), "submitDiagnostic", ["run_seconds": .integer(0)]))
    let id = try #require(text(answer["job_id"]))
    #expect(
      answer
        == .object([
          "job_id": .string(id), "state": .string("queued"), "sealed_to": .array([.string(Fleet.mac)]),
          "left_out": .array(
            [Fleet.linux, Fleet.otherMac, Fleet.vault].sorted().map {
              .object(["node": .string($0), "reason": .string("no_valid_prekey")])
            }),
          "refused": .array([]),
        ]))
    let jobs = try await recordedJobs(scene)
    #expect(jobs.map(\.jobID) == [id])
    #expect(jobs.first?.band == .batch)
  }
}

@Test(.timeLimit(.minutes(1)))
func submitDiagnosticSendsItsArguments() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let answer = try value(
      await run(
        try changeTools(scene, at: coordinator), "submitDiagnostic",
        [
          "exit_code": .integer(3), "max_runtime_seconds": .integer(30), "memory_bytes": .integer(1 << 20),
          "retry_safety": .string("side_effects"), "band": .string("ci"),
        ]))
    let id = try #require(text(answer["job_id"]))
    let job = try await scene.queue.job(id, for: CommandScene.client)
    #expect(job.band == .ci)
    #expect(job.retrySafety == .sideEffects)
    #expect(job.maxRuntimeSeconds == 30)
  }
}

/// A grant that asks for a touch: the client holds no presence key, so nothing is signed or sent.
@Test(.timeLimit(.minutes(1)))
func submitThatNeedsATouchIsRefused() async throws {
  let scene = try await CommandScene()
  try await scene.publish { document in
    document.roles.append(
      RosterRole(
        name: "touching-submitter", builtin: false,
        grants: [
          Grant(permission: "jobs.submit", scope: GrantScope(), condition: .device),
          Grant(permission: "roster.read", scope: GrantScope(), condition: .none),
          Grant(permission: "jobs.status.read", scope: GrantScope(own: true), condition: .none),
        ]))
    for index in document.identities.indices where document.identities[index].id == CommandScene.client {
      document.identities[index].bindings = [
        RoleBinding(role: "touching-submitter", scope: nil, expires: nil)
      ]
    }
  }
  try await serving(scene) { coordinator in
    let outcome = try await run(try changeTools(scene, at: coordinator), "submitDiagnostic")
    #expect(outcome == .refused(reason: "presence_required"))
    #expect(try await recordedJobs(scene).isEmpty)
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelJobCancels() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try await submitted(scene, at: coordinator)
    let answer = try value(
      await run(try changeTools(scene, at: coordinator), "cancelJob", ["job_id": .string(id)]))
    #expect(answer["job_id"] == .string(id))
    #expect(answer["state"] == .string("cancelled"))
    #expect(text(answer["state_reason"])?.isEmpty == false)
    #expect(try await state(of: id, in: scene) == .cancelled)
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelJobRefusesAMalformedID() async throws {
  let scene = try await CommandScene()
  let tools = try changeTools(scene, at: "http://127.0.0.1:1")
  #expect(
    try await run(tools, "cancelJob", ["job_id": .string("abc")])
      == .refused(reason: "The job id must be 64 lowercase hex digits."))
}

@Test(.timeLimit(.minutes(1)))
func refusedCancelGivesTheToken() async throws {
  let scene = try await CommandScene()
  let spec = try scene.fleet.jobSpec()
  _ = try await scene.queue.submit(spec)
  let id = try SignedObject(parsing: spec).contentHash.lowercaseHex
  try await serving(scene) { coordinator in
    let outcome = try await run(
      try changeTools(scene, at: coordinator), "cancelJob", ["job_id": .string(id)])
    #expect(outcome == .refused(reason: "not_found"))
    #expect(try await scene.queue.job(id, for: Fleet.laptop).state == .queued)
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelInterruptedInFlightIsOutcomeUnknown() async throws {
  let scene = try await CommandScene()
  let held = HeldAnswer()
  try await serving(scene, making: .holdsCancelAnswers(held)) { coordinator in
    let id = try await submitted(scene, at: coordinator)
    let tools = try changeTools(scene, at: coordinator)
    let call = Task { try await run(tools, "cancelJob", ["job_id": .string(id)]) }
    await held.arrived()
    call.cancel()
    #expect(try await call.value == .outcomeUnknown(jobID: id))
    held.release()
    #expect(try await state(of: id, in: scene) == .cancelled)
  }
}

@Test(.timeLimit(.minutes(1)))
func submitInterruptedInFlightNamesTheJob() async throws {
  let scene = try await CommandScene()
  let held = HeldAnswer()
  try await serving(scene, making: .holdsSubmitAnswers(held)) { coordinator in
    let tools = try changeTools(scene, at: coordinator)
    let call = Task { try await run(tools, "submitDiagnostic") }
    await held.arrived()
    call.cancel()
    let outcome = try await call.value
    held.release()
    let id = try #require(try await recordedJobs(scene).first?.jobID)
    #expect(outcome == .outcomeUnknown(jobID: id))
    #expect(outcome.toolResult.content.contains("It concerns job \(id); read it with getJob"))
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelWithTheCoordinatorDownIsRefused() async throws {
  let scene = try await CommandScene()
  let tools = try changeTools(scene, at: "http://127.0.0.1:1")
  let outcome = try await run(tools, "cancelJob", ["job_id": .string(String(repeating: "a", count: 64))])
  #expect(outcome == .refused(reason: "coordinator_unreachable"))
}

@Test(.timeLimit(.minutes(1)))
func rosterChangedIsSentAgainOnce() async throws {
  for (refusals, expected) in [(1, JobState.cancelled), (2, .queued)] {
    let scene = try await CommandScene()
    let changes = RosterChanges(refusing: refusals)
    try await serving(scene, making: .refusesCancelsAsRosterChanged(changes)) { coordinator in
      let id = try await submitted(scene, at: coordinator)
      let outcome = try await run(
        try changeTools(scene, at: coordinator), "cancelJob", ["job_id": .string(id)])
      #expect(changes.received == 2)
      if refusals == 1 {
        #expect(try value(outcome)["state"] == .string("cancelled"))
      } else {
        #expect(outcome == .refused(reason: "roster_changed"))
      }
      #expect(try await state(of: id, in: scene) == expected)
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func submitInterruptedAfterSigningSendsNothing() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let tools = try changeTools(scene, at: coordinator) { $0.beforeSignedSend = interruptBeforeSending }
    let outcome = try await Task { try await run(tools, "submitDiagnostic") }.value
    #expect(outcome == .refused(reason: "interrupted"))
    #expect(try await recordedJobs(scene).isEmpty)
  }
}

@Test(.timeLimit(.minutes(1)))
func cancelInterruptedAfterSigningSendsNothing() async throws {
  let scene = try await CommandScene()
  try await serving(scene) { coordinator in
    let id = try await submitted(scene, at: coordinator)
    let tools = try changeTools(scene, at: coordinator) { $0.beforeSignedSend = interruptBeforeSending }
    let outcome = try await Task { try await run(tools, "cancelJob", ["job_id": .string(id)]) }.value
    #expect(outcome == .refused(reason: "interrupted"))
    #expect(try await state(of: id, in: scene) == .queued)
  }
}

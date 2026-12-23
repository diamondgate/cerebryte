import CerebryteAgent
import Foundation
import Testing

/// A signed change with a required job and an optional band that defaults to `batch`.
private func defaultingTool(_ handler: any ToolHandler) -> Tool {
  Tool(
    definition: ToolDefinition(
      name: "submitDiagnostic", description: "",
      parameters: [
        Parameter(name: "job_id", kind: .string(maxLength: 64), required: true, description: ""),
        Parameter(name: "band", kind: .enumeration(["batch", "urgent"]), required: false, description: ""),
      ],
      effect: .signedChange, touchPossible: false),
    handler: handler,
    resolve: { input in
      guard case .object(var members) = input else { return input }
      if members["band"] == nil { members["band"] = .string("batch") }
      return .object(members)
    })
}

private let submittedJob = String(repeating: "5a", count: 32)
private let bandless = ToolCall(
  id: "s", name: "submitDiagnostic", input: .object(["job_id": .string(submittedJob)]))
private let resolvedBandless = ToolCall(
  id: "s", name: "submitDiagnostic",
  input: .object(["job_id": .string(submittedJob), "band": .string("batch")]))

@Test(.timeLimit(.minutes(1))) func aToolResolvesNothingUnlessItSaysHow() {
  let input = JSONValue.object(["job_id": .string("j")])
  #expect(tool("getJob", .read, CountingHandler()).resolve(input) == input)
}

@Test(.timeLimit(.minutes(1))) func theApprovalTheHandlerAndTheJournalSeeTheResolvedCall() async throws {
  try await withTemporaryDirectory { directory in
    let journal = try AuditJournal(path: directory + "/audit.jsonl")
    let handler = CountingHandler()
    let approver = RecordingApprover(.once)
    let conversation = try conversation(
      ScriptedProvider(turns: [calling(bandless), done]), approver: approver,
      extraTools: [defaultingTool(handler)], journal: journal)

    let events = await events(of: conversation.send("submit"))

    #expect(approver.requests.map(\.call) == [resolvedBandless])
    #expect(
      approver.requests.first?.summary == [#"band: "batch" (default)"#, #"job_id: "\#(submittedJob)""#])
    #expect(handler.inputs == [resolvedBandless.input])
    // The events carry the model's call, as its tool line shows it.
    #expect(events.contains(.toolStarted(bandless)))
    let lines = try String(contentsOfFile: directory + "/audit.jsonl", encoding: .utf8).split(separator: "\n")
    let entries = try lines.map { try JSONDecoder().decode(AuditEntry.self, from: Data($0.utf8)) }
    #expect(entries.map(\.arguments) == [resolvedBandless.input, resolvedBandless.input])
    // The model's own call stays in the history as it made it.
    let history = await conversation.history
    #expect(history.contains { $0.parts.contains(.toolCall(bandless)) })
  }
}

@Test(.timeLimit(.minutes(1))) func aDenyOnADefaultRefusesACallThatLeavesItOut() async throws {
  let handler = CountingHandler()
  let approver = RecordingApprover(.once)
  let conversation = try conversation(
    ScriptedProvider(turns: [calling(bandless), done]), approver: approver,
    rules: [
      PermissionRule(
        effect: .deny, tool: "submitDiagnostic", match: ["band": .string("batch")], source: .file)
    ],
    extraTools: [defaultingTool(handler)])

  let events = await events(of: conversation.send("submit"))

  #expect(handler.inputs.isEmpty)
  #expect(approver.requests.isEmpty)
  #expect(events.contains(.toolFinished(bandless, summary: "denied by a rule")))
}

@Test(.timeLimit(.minutes(1))) func aChangeSummaryNamesItsJob() async throws {
  let known = CountingHandler(.result(.object(["job_id": .string(submittedJob)]), untrusted: []))
  let unknown = CountingHandler(.outcomeUnknown(jobID: cancelledJob))
  let read = CountingHandler(.result(.object(["job_id": .string("j1")]), untrusted: []))
  for (handler, summary) in [
    (known, "done (job \(submittedJob))"), (unknown, "outcome unknown (job \(cancelledJob))"),
  ] {
    let conversation = try conversation(
      ScriptedProvider(turns: [calling(bandless), done]), approver: RecordingApprover(.once),
      extraTools: [defaultingTool(handler)])
    let events = await events(of: conversation.send("submit"))
    #expect(events.contains(.toolFinished(bandless, summary: summary)))
  }
  // A read names no job.
  let conversation = try conversation(ScriptedProvider(turns: [calling(readCall), done]), read: read)
  #expect(await events(of: conversation.send("look")).contains(.toolFinished(readCall, summary: "done")))
}

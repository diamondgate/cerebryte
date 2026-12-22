import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func journalCreatesFile0600AndAppendsSortedLines() throws {
  try withTemporaryDirectory { directory in
    let path = directory + "/audit.jsonl"
    let journal = try AuditJournal(path: path)
    #expect(try permissions(of: path) == 0o600)

    journal.record(entry(tool: "cancelJob", jobID: "j1"))
    // A second journal on the same file appends to it.
    try AuditJournal(path: path).record(entry(tool: "getJob", jobID: nil))

    let expected =
      #"{"arguments":{"b":2,"jobId":"a\nb/c"},"conversation":"one","decision":"approved","#
      + #""decisionSource":"prompt","jobID":"j1","outcome":"ok","time":7,"tool":"cancelJob"}"# + "\n"
      + #"{"arguments":{"b":2,"jobId":"a\nb/c"},"conversation":"one","decision":"approved","#
      + #""decisionSource":"prompt","outcome":"ok","time":7,"tool":"getJob"}"# + "\n"
    #expect(try String(contentsOfFile: path, encoding: .utf8) == expected)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [0o620, 0o640, 0o604, 0o700])
func journalRefusesGroupWritable(mode: Int) throws {
  try withTemporaryDirectory { directory in
    let path = directory + "/audit.jsonl"
    #expect(FileManager.default.createFile(atPath: path, contents: nil))
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)

    #expect(throws: AuditJournalError.wrongPermissions) { try AuditJournal(path: path) }
  }
}

@Test(.timeLimit(.minutes(1))) func journalRefusesWhatIsNotARegularFile() throws {
  try withTemporaryDirectory { directory in
    let target = directory + "/target"
    _ = try AuditJournal(path: target)
    let link = directory + "/link"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

    #expect(throws: AuditJournalError.notRegular) { try AuditJournal(path: link) }
    #expect(throws: AuditJournalError.notRegular) { try AuditJournal(path: "/dev/null") }
    #expect(throws: AuditJournalError.cannotOpen) { try AuditJournal(path: directory + "/none/audit") }
  }
}

@Test(.timeLimit(.minutes(1))) func journalWritesNothingToAFileMadeUnsafeAfterItWasOpened() throws {
  try withTemporaryDirectory { directory in
    let path = directory + "/audit.jsonl"
    let journal = try AuditJournal(path: path)
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path)

    journal.record(entry(tool: "cancelJob", jobID: nil))

    #expect(try String(contentsOfFile: path, encoding: .utf8).isEmpty)
  }
}

@Test(.timeLimit(.minutes(1))) func journalNeverContainsAssistantText() async throws {
  let provider = ScriptedProvider(turns: [
    [.textDelta("SECRET-TEXT"), .toolCall(cancelCall), .stop(.toolUse)],
    [.textDelta("SECRET-TEXT"), .stop(.endTurn)],
  ])

  let lines = try await journaled(provider, approver: RecordingApprover(.once))

  #expect(lines.count == 1)
  #expect(lines.allSatisfy { !$0.contains("SECRET-TEXT") })
}

@Test(.timeLimit(.minutes(1))) func readsAreNotJournaled() async throws {
  let provider = ScriptedProvider(turns: [calling(readCall), done])

  #expect(try await journaled(provider).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func signedChangesAreJournaledWithTheirDecision() async throws {
  let provider = ScriptedProvider(turns: [calling(cancelCall), calling(cancelCall), done])
  let started = Int64(Date().timeIntervalSince1970)

  let lines = try await journaled(provider, approver: RecordingApprover(.session(exactArguments: true)))
  let entries = try lines.map { try JSONDecoder().decode(AuditEntry.self, from: Data($0.utf8)) }

  #expect(entries.map(\.decision) == ["approved_session", "auto_allowed"])
  #expect(entries.map(\.decisionSource) == ["prompt", "session"])
  #expect(entries.map(\.outcome) == ["ok", "ok"])
  #expect(entries.map(\.tool) == ["cancelJob", "cancelJob"])
  #expect(entries.map(\.arguments) == [cancelCall.input, cancelCall.input])
  #expect(entries.map(\.jobID) == ["j1", "j1"])
  #expect(Set(entries.map(\.conversation)).count == 1)
  #expect(entries.allSatisfy { $0.time >= started && $0.conversation.isEmpty == false })
}

@Test(.timeLimit(.minutes(1))) func declinesAndRefusalsAreJournaled() async throws {
  let declined = try await journaled(
    ScriptedProvider(turns: [calling(cancelCall), done]), approver: RecordingApprover(.decline))
  let denied = try await journaled(
    ScriptedProvider(turns: [calling(readCall), done]),
    rules: [PermissionRule(effect: .deny, tool: "getJob", match: [:], source: .file)])
  let refused = try await journaled(
    ScriptedProvider(turns: [calling(readCall), done]), read: CountingHandler(.refused(reason: "no")))

  let entries = try (declined + denied + refused).map {
    try JSONDecoder().decode(AuditEntry.self, from: Data($0.utf8))
  }
  #expect(entries.map(\.decision) == ["declined", "denied_by_rule", "auto_allowed"])
  #expect(entries.map(\.decisionSource) == ["prompt", "file", "builtin"])
  #expect(entries.map(\.outcome) == ["declined", "denied", "refused"])
}

@Test(.timeLimit(.minutes(1))) func theJobIDOfAResultIsJournaled() async throws {
  let result = ToolOutcome.result(.object(["jobId": .string("new")]), untrusted: [])

  let lines = try await journaled(
    ScriptedProvider(turns: [calling(cancelCall), done]), cancel: CountingHandler(result),
    approver: RecordingApprover(.once))

  let entry = try JSONDecoder().decode(AuditEntry.self, from: Data(try #require(lines.first).utf8))
  #expect(entry.jobID == "new")
}

private func entry(tool: String, jobID: String?) -> AuditEntry {
  AuditEntry(
    time: 7, conversation: "one", tool: tool,
    arguments: .object(["jobId": .string("a\nb/c"), "b": .integer(2)]), decision: "approved",
    decisionSource: "prompt", jobID: jobID, outcome: "ok")
}

private func permissions(of path: String) throws -> Int? {
  try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
}

/// The journal's lines after one turn.
private func journaled(
  _ provider: ScriptedProvider, read: CountingHandler = CountingHandler(),
  cancel: CountingHandler = CountingHandler(), approver: RecordingApprover = RecordingApprover(.decline),
  rules: [PermissionRule] = []
) async throws -> [String] {
  let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
  defer { try? FileManager.default.removeItem(atPath: path) }
  let journal = try AuditJournal(path: path)
  let conversation = try conversation(
    provider, read: read, cancel: cancel, approver: approver, rules: rules, journal: journal)
  _ = await events(of: conversation.send("go"))
  return try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
}

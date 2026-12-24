import CerebryteAgent
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Logging
import Synchronization
import Testing

@testable import cerebryte

// MARK: keeping and loading

/// A conversation kept as it happens, through its `onAppend`, loads as the same history, with the provider's own
/// content byte for byte, and every kind of line is written.
@Test(.timeLimit(.minutes(1))) func writeAndLoadRoundTrip() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  let provider = ScriptedProvider(
    id: "p",
    turns: [
      [
        .textDelta("Looking."), .toolCall(lookUp), .assistantContent(provider: "p", thinkingThenCall),
        .stop(.toolUse),
      ],
      [.textDelta("Two jobs run."), .assistantContent(provider: "p", textBlocks), .stop(.endTurn)],
    ])
  let conversation = try converse(with: provider, id: id) { writer.append($0) }
  for await _ in await conversation.send("what is running? é/\u{9B}\u{202E}") {}
  writer.toolCall(lookUp)
  writer.approval(.session(exactArguments: true), for: lookUp)
  writer.route("quick")
  writer.title("What is running")
  await writer.flush()

  let loaded = try store.load(id)
  let history = await conversation.history
  #expect(history.count == 4)
  #expect(loaded.history == history)
  for (kept, original) in zip(loaded.history, history) {
    #expect(
      try JSONValue.object(kept.providerContent).encoded()
        == JSONValue.object(original.providerContent).encoded())
  }
  #expect(loaded.id == id)
  #expect(loaded.routes == ["quick"])
  #expect(loaded.title == "What is running")
  #expect(!loaded.endsUnanswered)
  #expect(
    try kinds(in: transcriptPath(id, in: state)) == [
      "operator", "assistant", "tool_result", "assistant", "tool_call", "approval", "route", "title",
    ])
}

/// What a terminal could take for a command is escaped in the file, and loads back as it was.
@Test(.timeLimit(.minutes(1))) func terminalControlsAreEscapedOnDisk() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  let hostile = "\u{1B}[2J\u{9B}31m\u{202E}\u{2066}done"
  writer.append(ModelMessage(role: .operator_, parts: [.text(hostile)]))
  await writer.flush()

  let bytes = try #require(FileManager.default.contents(atPath: transcriptPath(id, in: state)))
  #expect(!bytes.contains(0x1B))
  for scalar in ["\u{9B}", "\u{202E}", "\u{2066}"] {
    #expect(!String(decoding: bytes, as: UTF8.self).contains(scalar))
  }
  #expect(try store.load(id).history == [ModelMessage(role: .operator_, parts: [.text(hostile)])])
}

@Test(.timeLimit(.minutes(1))) func directoryIs0700AndFiles0600() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  // Nothing is made for a conversation with nothing in it.
  #expect(!FileManager.default.fileExists(atPath: transcriptPath(id, in: state)))

  writer.append(asked)
  await writer.flush()

  #expect(try state.mode(of: state.file("transcripts")) == 0o700)
  #expect(try state.mode(of: transcriptPath(id, in: state)) == 0o600)
}

@Test(.timeLimit(.minutes(1)), arguments: [0o755, 0o750, 0o701, 0o500])
func directoryOpenToOthersIsRefused(mode: Int) throws {
  let state = try TemporaryDirectory()
  try #require(mkdir(state.file("transcripts"), 0o700) == 0)
  try #require(chmod(state.file("transcripts"), mode_t(mode)) == 0)
  let store = keeping(in: state)
  let refusal = TranscriptError.unsafeFile("transcripts has mode 0\(String(mode, radix: 8)), not 0700")

  #expect(throws: refusal) { try store.writer(for: UUID().uuidString) }
  #expect(throws: refusal) { try store.load(UUID().uuidString) }
  #expect(throws: refusal) { try store.list(limit: 20) }
}

@Test(.timeLimit(.minutes(1)), arguments: [0o640, 0o604, 0o644, 0o660])
func groupReadableFileIsRefused(mode: Int) async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  let store = keeping(in: state, logger: log.logger)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  await writer.flush()
  let path = transcriptPath(id, in: state)
  try #require(chmod(path, mode_t(mode)) == 0)
  let refusal = TranscriptError.unsafeFile(
    "transcripts/\(id).jsonl has mode 0\(String(mode, radix: 8)), not 0600")

  #expect(throws: refusal) { try store.load(id) }
  // Held, it is refused as in use before anything else is looked at.
  #expect(throws: TranscriptError.inUse) { try store.writer(for: id) }

  // A writer already made writes nothing to it, says so once, and keeps nothing more of the conversation.
  writer.append(reply)
  await writer.flush()
  // It let go when it stopped, so another is refused for the mode.
  #expect(throws: refusal) { try store.writer(for: id) }
  try #require(chmod(path, 0o600) == 0)
  writer.append(asked)
  await writer.flush()
  #expect(
    log.lines("tui_transcript_write_failed") == [
      [
        "conversation": "\(id)",
        "reason": "transcripts/\(id).jsonl has mode 0\(String(mode, radix: 8)), not 0600",
      ]
    ])
  #expect(try store.load(id).history == [asked])
}

@Test(.timeLimit(.minutes(1))) func symlinkIsRefused() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let kept = UUID().uuidString
  let writer = try store.writer(for: kept)
  writer.append(asked)
  await writer.flush()

  // A link in place of a transcript.
  let linked = UUID().uuidString
  try FileManager.default.createSymbolicLink(
    atPath: transcriptPath(linked, in: state), withDestinationPath: transcriptPath(kept, in: state))
  let linkRefusal = TranscriptError.unsafeFile("transcripts/\(linked).jsonl is a symbolic link")
  #expect(throws: linkRefusal) { try store.load(linked) }
  #expect(throws: linkRefusal) { try store.writer(for: linked) }

  // A link in place of the directory.
  let other = try TemporaryDirectory()
  try FileManager.default.createSymbolicLink(
    atPath: other.file("transcripts"), withDestinationPath: state.file("transcripts"))
  let log = CapturedLog()
  let linkedStore = keeping(in: other, logger: log.logger)
  let directoryRefusal = TranscriptError.unsafeFile("transcripts is a symbolic link")
  #expect(throws: directoryRefusal) { try linkedStore.load(kept) }
  #expect(throws: directoryRefusal) { try linkedStore.writer(for: kept) }
  #expect(throws: directoryRefusal) { try linkedStore.list(limit: 20) }
  #expect(linkedStore.prune(now: Date.distantFuture) == 0)
  #expect(log.lines("tui_transcripts_not_pruned") == [["reason": "transcripts is a symbolic link"]])
  #expect(try store.load(kept).history == [asked])
}

/// Checked against a user id the test gives, since no test can make a file another user owns.
@Test(.timeLimit(.minutes(1))) func otherOwnerIsRefused() async throws {
  let state = try TemporaryDirectory()
  let id = UUID().uuidString
  let writer = try keeping(in: state).writer(for: id)
  writer.append(asked)
  await writer.flush()
  let log = CapturedLog()
  let store = TranscriptStore(
    stateDirectory: state.path, settings: TuiSettings(), clock: ManualClock(1_000), logger: log.logger,
    userID: geteuid() + 1)
  let refusal = TranscriptError.unsafeFile("transcripts belongs to another user")

  #expect(throws: refusal) { try store.load(id) }
  #expect(throws: refusal) { try store.writer(for: id) }
  #expect(throws: refusal) { try store.list(limit: 20) }
  #expect(store.prune(now: Date.distantFuture) == 0)
  #expect(log.lines("tui_transcripts_not_pruned") == [["reason": "transcripts belongs to another user"]])
  #expect(FileManager.default.fileExists(atPath: transcriptPath(id, in: state)))
}

/// A transcript holds only what its writer wrote: a name that no conversation has finds nothing, and writes nowhere.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["", "../tui-settings", "x.jsonl", UUID().uuidString.lowercased(), UUID().uuidString])
func unknownTranscriptIsNotFound(id: String) throws {
  let state = try TemporaryDirectory()
  try #require(mkdir(state.file("transcripts"), 0o700) == 0)
  let store = keeping(in: state)

  #expect(throws: TranscriptError.notFound) { try store.load(id) }
}

@Test(.timeLimit(.minutes(1)), arguments: ["", "../tui-settings", "a/b", UUID().uuidString.lowercased()])
func writerRefusesWhatIsNotAConversationID(id: String) throws {
  let state = try TemporaryDirectory()

  #expect(throws: TranscriptError.unsafeFile("not a conversation id")) {
    try keeping(in: state).writer(for: id)
  }
  #expect(!FileManager.default.fileExists(atPath: state.file("transcripts")))
}

// MARK: damaged and unfinished

@Test(.timeLimit(.minutes(1)), arguments: [1, 9])
func truncatedLastLineIsDamaged(cut: Int) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept([asked, calls, answered], in: store, of: state)
  let path = transcriptPath(id, in: state)
  let file = try #require(FileHandle(forUpdatingAtPath: path))
  try file.truncate(atOffset: try file.seekToEnd() - UInt64(cut))
  try file.close()

  #expect(throws: TranscriptError.damaged(line: 3)) { try store.load(id) }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "not json", "", "{}", #"{"kind":"title","time":1}"#, #"{"kind":"summary","time":1,"title":"x"}"#,
    #"{"kind":"title","time":1,"title":"a","title":"b"}"#,
    #"{"kind":"assistant","time":1,"message":{"v":1,"role":"operator","parts":[],"providerContent":{}}}"#,
    #"{"kind":"operator","time":1,"message":{"v":2,"role":"operator","parts":[],"providerContent":{}}}"#,
    // A member the kind does not have, even one another kind has.
    #"{"kind":"title","time":1,"title":"a","note":"b"}"#,
    #"{"kind":"route","time":1,"route":"quick","title":"a"}"#,
    #"{"kind":"withdrawn","time":1,"count":1,"id":"1"}"#,
    #"{"kind":"tool_call","time":1,"id":"1","name":"getJob","input":{},"decision":"once"}"#,
    #"{"kind":"approval","time":1,"decision":"once","id":"1","name":"getJob","input":{}}"#,
    #"{"kind":"operator","time":1,"route":"quick","message":{"v":1,"role":"operator","parts":[{"kind":"text","text":"a"}],"providerContent":{}}}"#,
    #"{"kind":"operator","time":1,"message":{"v":1,"role":"operator","parts":[{"kind":"text","text":"a"}],"providerContent":{},"id":"1"}}"#,
    #"{"kind":"operator","time":1,"message":{"v":1,"role":"operator","parts":[{"kind":"text","text":"a","isError":false}],"providerContent":{}}}"#,
  ])
func unreadableLineIsDamaged(line: String) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept([asked, reply, asked], in: store, of: state)
  let path = transcriptPath(id, in: state)
  var lines = try String(contentsOfFile: path, encoding: .utf8).split(
    separator: "\n", omittingEmptySubsequences: false)
  lines[1] = Substring(line)
  try replaceContents(of: path, with: lines.joined(separator: "\n"))

  #expect(throws: TranscriptError.damaged(line: 2)) { try store.load(id) }
}

/// Only a history a conversation could have had loads: each result answers a call of the message before it, once.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      [asked, calls, ModelMessage(role: .operator_, parts: [result("1"), result("1")])],
      TranscriptError.damaged(line: 3)
    ),
    ([calls, answered], .damaged(line: 1)),
    ([asked, calls, asked], .damaged(line: 3)),
    ([asked, answered], .damaged(line: 2)),
    (
      [asked, ModelMessage(role: .assistant, parts: [.toolCall(lookUp), .toolCall(lookUp)])],
      .damaged(line: 2)
    ),
    ([asked, ModelMessage(role: .operator_, parts: [])], .damaged(line: 2)),
    // A call id is the conversation's once: not again in a later message.
    ([asked, calls, answered, calls, answered], .damaged(line: 4)),
  ])
func historyThatCannotResumeIsRefused(history: [ModelMessage], refusal: TranscriptError) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept(history, in: store, of: state)

  #expect(throws: refusal) { try store.load(id) }
}

/// A conversation that stopped as its tools ran, as when a signal ends the client, loads without the request for
/// them and without whatever was written after it, as a release would have cut it.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([asked], calls), ([asked, reply, asked], calls),
    ([asked, calls, answered], ModelMessage(role: .assistant, parts: [.toolCall(otherCall)])),
  ])
func callsWithoutResultsAreLeftOut(before: [ModelMessage], unanswered: ModelMessage) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept(before + [unanswered], in: store, of: state)
  let path = transcriptPath(id, in: state)
  let file = try #require(FileHandle(forWritingAtPath: path))
  try file.seekToEnd()
  for line in [
    #"{"id":"1","input":{},"kind":"tool_call","name":"getJob","time":1}"#,
    #"{"kind":"route","route":"quick","time":1}"#,
  ] { try file.write(contentsOf: Data((line + "\n").utf8)) }
  try file.close()

  let loaded = try store.load(id)

  #expect(loaded.history == before)
  #expect(loaded.routes.isEmpty)
  #expect(loaded.endsUnanswered == (before.last == asked))
  let end = try lineEnd(before.count, of: path)
  #expect(loaded.cut == .init(end: end, messages: [unanswered]))
}

/// What the provider is sent back of a message is its own content, so that content must say what the parts say: the
/// operator's messages have none, and the model's calls are the ones in it, in order, with the same input.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    [ModelMessage(role: .operator_, parts: [.text("what is running?")], providerContent: ["p": textBlocks])],
    [
      asked,
      ModelMessage(role: .assistant, parts: [.text("Looking.")], providerContent: ["p": thinkingThenCall]),
    ],
    [
      asked, ModelMessage(role: .assistant, parts: [.toolCall(lookUp)], providerContent: ["p": textBlocks]),
      answered,
    ],
    [
      asked,
      ModelMessage(
        role: .assistant, parts: [.toolCall(ToolCall(id: "1", name: "getJob", input: .object([:])))],
        providerContent: ["p": thinkingThenCall]),
      answered,
    ],
    [
      asked,
      ModelMessage(
        role: .assistant, parts: [.toolCall(ToolCall(id: "1", name: "getPolicy", input: lookUp.input))],
        providerContent: ["p": thinkingThenCall]),
      answered,
    ],
    [
      asked,
      ModelMessage(
        role: .assistant, parts: [.toolCall(lookUp), .toolCall(otherCall)],
        providerContent: ["p": .array([useBlock(otherCall), useBlock(lookUp)])]),
      ModelMessage(role: .operator_, parts: [result("1"), result("2")]),
    ],
    [
      asked,
      ModelMessage(role: .assistant, parts: [.text("Nothing.")], providerContent: ["p": .string("Nothing.")]),
    ],
    [
      asked,
      ModelMessage(
        role: .assistant, parts: [.toolCall(lookUp)],
        providerContent: ["p": thinkingThenCall, "q": textBlocks]),
      answered,
    ],
  ])
func providerContentThatSaysOtherwiseIsDamaged(history: [ModelMessage]) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept(history, in: store, of: state)
  let line = history.count == 1 ? 1 : 2

  #expect(throws: TranscriptError.damaged(line: line)) { try store.load(id) }
}

/// Content whose calls are the parts', with anything else beside them, loads as it was.
@Test(.timeLimit(.minutes(1))) func providerContentThatAgreesLoads() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let both = ModelMessage(
    role: .assistant, parts: [.text("Looking."), .toolCall(lookUp), .toolCall(otherCall)],
    providerContent: [
      "p": .array([
        .object(["type": .string("text"), "text": .string("Looking.")]), useBlock(lookUp),
        .object(["type": .string("server_tool_use"), "id": .string("s1"), "name": .string("web_search")]),
        useBlock(otherCall),
      ])
    ])
  let history = [asked, both, ModelMessage(role: .operator_, parts: [result("1"), result("2")])]
  let id = try await kept(history, in: store, of: state)

  #expect(try store.load(id).history == history)
}

/// A history that ends in the operator's text, which nothing answered, loads and says so; one that ends in results
/// alone, as an interrupted turn does, waits for nothing.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([asked], true), ([asked, reply], false), ([asked, calls, answered], false), ([asked, asked], true),
  ])
func unansweredEndIsReported(history: [ModelMessage], endsUnanswered: Bool) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept(history, in: store, of: state)

  let loaded = try store.load(id)
  #expect(loaded.history == history)
  #expect(loaded.endsUnanswered == endsUnanswered)
}

/// A tool input as deeply nested as the provider path takes is either kept exactly or refused as it is written,
/// and then nothing after it is kept: the transcript always loads. A line adds levels above the input, so one up to
/// 59 deep is kept, and from 60 to the provider's 64 it is refused.
@Test(.timeLimit(.minutes(1))) func deepestToolInputLoadsOrIsRefusedWhenWritten() async throws {
  var accepted = 0
  while case .some = try deepMessage(levels: accepted + 1) { accepted += 1 }
  #expect(accepted == 64)

  for (levels, isKept) in [(40, true), (59, true), (60, false), (accepted, false)] {
    let state = try TemporaryDirectory()
    let log = CapturedLog()
    let store = keeping(in: state, logger: log.logger)
    let deep = try #require(try deepMessage(levels: levels))
    let id = try await kept([asked, deep, answered, reply], in: store, of: state)

    let loaded = try store.load(id)
    if isKept {
      #expect(loaded.history == [asked, deep, answered, reply], "\(levels) levels")
      #expect(log.lines("tui_transcript_write_failed").isEmpty, "\(levels) levels")
    } else {
      #expect(loaded.history == [asked], "\(levels) levels")
      #expect(loaded.endsUnanswered)
      #expect(
        log.lines("tui_transcript_write_failed") == [
          [
            "conversation": "\(id)",
            "reason": "a line would not load back: it is nested too deeply or not JSON",
          ]
        ], "\(levels) levels")
    }
  }
}

// MARK: one writer, and what a failure leaves

/// One writer at a time holds a transcript, whether in this process or another: a second is refused until the
/// first is released. Reading it is not held up.
@Test(.timeLimit(.minutes(1))) func secondWriterIsRefusedWhileTheFirstHolds() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  var first: TranscriptWriter? = try store.writer(for: id)
  first?.append(asked)
  await first?.flush()

  #expect(throws: TranscriptError.inUse) { try store.writer(for: id) }
  #expect(try store.load(id).history == [asked])

  first = nil
  let second = try store.writer(for: id)
  second.append(reply)
  await second.flush()
  #expect(try store.load(id).history == [asked, reply])
}

/// How a writer comes to let go of its transcript.
enum LettingGo: CaseIterable {
  case released, releasedAwaitingResults, failedLine, dropped
}

/// A child being started has a copy of every descriptor of this process until it execs, and a lock lasts as long as
/// any copy does, unless it is given up. So a writer gives its lock up, however it lets go.
@Test(.timeLimit(.minutes(1)), arguments: LettingGo.allCases)
func transcriptCanBeTakenUpWhileACopyOfItsDescriptorIsOpen(way: LettingGo) async throws {
  let state = try TemporaryDirectory()
  // The third flush is the second line's, after the directory and the first line.
  let store = keeping(in: state, flush: FailingFlush(failing: way == .failedLine ? 3 : .max).flush)
  let id = UUID().uuidString
  var writer: TranscriptWriter? = try store.writer(for: id)
  writer?.append(asked)
  await writer?.flush()
  let copy = try copyOfWriterDescriptor(of: transcriptPath(id, in: state))
  defer { close(copy) }

  switch way {
  case .released: await writer?.release()
  case .releasedAwaitingResults:
    writer?.append(calls)
    await writer?.release()
  case .failedLine:
    writer?.append(reply)
    await writer?.flush()
  case .dropped: writer = nil
  }

  _ = try store.writer(for: id)
}

/// Two writers made for a conversation that has no transcript yet: the first to write makes it, and the other keeps
/// nothing.
@Test(.timeLimit(.minutes(1))) func secondNewWriterOfOneConversationKeepsNothing() async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  let store = keeping(in: state, logger: log.logger)
  let id = UUID().uuidString
  let first = try store.writer(for: id)
  let second = try store.writer(for: id)
  first.append(asked)
  await first.flush()
  second.append(reply)
  await second.flush()
  first.append(reply)
  await first.flush()

  #expect(try store.load(id).history == [asked, reply])
  #expect(
    log.lines("tui_transcript_write_failed") == [
      ["conversation": "\(id)", "reason": "transcripts/\(id).jsonl was made by something else"]
    ])
}

/// A conversation resumed later adds to its transcript, which keeps every line it had.
@Test(.timeLimit(.minutes(1))) func resumedTranscriptIsAddedTo() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept([asked, calls, answered, reply], in: store, of: state)
  let path = transcriptPath(id, in: state)
  let before = try #require(FileManager.default.contents(atPath: path))

  let resumed = try store.writer(for: id)
  let later = ModelMessage(role: .operator_, parts: [.text("and now?")])
  resumed.route("quick")
  resumed.append(later)
  resumed.append(reply)
  resumed.title("Later")
  await resumed.flush()

  let loaded = try store.load(id)
  #expect(loaded.history == [asked, calls, answered, reply, later, reply])
  #expect(loaded.routes == ["quick"])
  #expect(loaded.title == "Later")
  #expect(try #require(FileManager.default.contents(atPath: path)).prefix(before.count) == before)
  #expect(try state.mode(of: path) == 0o600)
}

/// A line that fails after the model asked for tools takes that request with it, so that the transcript still loads.
@Test(.timeLimit(.minutes(1))) func failedLineCutsBackToWhereEveryCallIsAnswered() async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  // The fifth flush is the results': after the directory, the operator's text, the call and a tool call line.
  let store = keeping(in: state, logger: log.logger, flush: FailingFlush(failing: 5).flush)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  writer.append(calls)
  writer.toolCall(lookUp)
  writer.append(answered)
  writer.append(reply)
  await writer.flush()

  let loaded = try store.load(id)
  #expect(loaded.history == [asked])
  #expect(loaded.endsUnanswered)
  #expect(try kinds(in: transcriptPath(id, in: state)) == ["operator"])
  #expect(
    log.lines("tui_transcript_write_failed") == [
      ["conversation": "\(id)", "reason": "transcripts/\(id).jsonl cannot be written"]
    ])
  // The writer released the transcript when it stopped.
  _ = try store.writer(for: id)
}

/// A writer released while the model's calls still wait for their results, as at a quit that could not wait for
/// them, cuts the transcript back to where every call is answered, so that it still loads; the journal keeps the
/// calls.
@Test(.timeLimit(.minutes(1))) func writerReleasedWhileResultsAreAwaitedCutsBack() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  writer.append(reply)
  writer.append(asked)
  writer.append(calls)
  writer.toolCall(lookUp)
  writer.approval(.once, for: lookUp)
  await writer.release()

  let loaded = try store.load(id)
  #expect(loaded.history == [asked, reply, asked])
  #expect(loaded.endsUnanswered)
  #expect(try kinds(in: transcriptPath(id, in: state)) == ["operator", "assistant", "operator"])
}

/// A writer released once every call has its results keeps everything it was given.
@Test(.timeLimit(.minutes(1))) func writerReleasedOnceResultsAreInKeepsAll() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  for message in [asked, calls, answered] { writer.append(message) }
  writer.title("Looking up")
  await writer.release()

  #expect(try store.load(id).history == [asked, calls, answered])
  #expect(try kinds(in: transcriptPath(id, in: state)) == ["operator", "assistant", "tool_result", "title"])
}

/// A transcript whose first line fails is removed, rather than left empty for the list to show.
@Test(.timeLimit(.minutes(1))) func failedFirstLineLeavesNoTranscript() async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  // The second flush is the first line's, after the directory's.
  let store = keeping(in: state, logger: log.logger, flush: FailingFlush(failing: 2).flush)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  writer.append(reply)
  await writer.flush()

  #expect(!FileManager.default.fileExists(atPath: transcriptPath(id, in: state)))
  #expect(try store.list(limit: 20) == [])
  #expect(log.lines("tui_transcript_write_failed").count == 1)
  let again = try store.writer(for: id)
  again.append(asked)
  await again.flush()
  #expect(try store.load(id).history == [asked])
}

/// A new transcript's name is flushed to disk as its lines are, its directory first.
@Test(.timeLimit(.minutes(1))) func newTranscriptsDirectoryIsFlushedAsItsLinesAre() async throws {
  let state = try TemporaryDirectory()
  let kinds = Mutex<[mode_t]>([])
  let store = keeping(in: state) { descriptor in
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return false }
    kinds.withLock { $0.append(info.st_mode & S_IFMT) }
    return AuditJournal.flush(descriptor)
  }
  let writer = try store.writer(for: UUID().uuidString)
  writer.append(asked)
  await writer.release()

  #expect(kinds.withLock { $0 } == [S_IFDIR, S_IFREG])
}

/// When the directory of a new transcript cannot be flushed, the new file is removed, unless its name is by then
/// another file's.
@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func newTranscriptIsRemovedWhenItsDirectoryCannotBeFlushed(replaced: Bool) async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  let id = UUID().uuidString
  let path = transcriptPath(id, in: state)
  let other = state.file("other")
  try write("another's", to: other, mode: 0o600)
  let store = keeping(in: state, logger: log.logger) { _ in
    if replaced { #expect(rename(other, path) == 0) }
    return false
  }
  let writer = try store.writer(for: id)
  writer.append(asked)
  await writer.release()

  #expect(FileManager.default.contents(atPath: path) == (replaced ? Data("another's".utf8) : nil))
  #expect(
    log.lines("tui_transcript_write_failed") == [
      ["conversation": "\(id)", "reason": "transcripts cannot be written"]
    ])
}

/// Nor is the lock of a transcript whose making failed left to a copy of its descriptor. Its name is moved aside
/// meanwhile, so that the file outlives the failure.
@Test(.timeLimit(.minutes(1))) func transcriptThatFailedToBeMadeIsNotLeftLocked() async throws {
  let state = try TemporaryDirectory()
  let id = UUID().uuidString
  let path = transcriptPath(id, in: state)
  let aside = state.file("aside")
  let copy = Mutex<Int32?>(nil)
  let store = keeping(in: state) { _ in
    do {
      let held = try copyOfWriterDescriptor(of: path)
      copy.withLock { $0 = held }
      #expect(rename(path, aside) == 0)
    } catch {
      Issue.record(error)
    }
    return false
  }
  let writer = try store.writer(for: id)
  writer.append(asked)
  await writer.release()
  let held = try #require(copy.withLock { $0 })
  defer { close(held) }

  try #require(rename(aside, path) == 0)
  _ = try store.writer(for: id)
}

/// A transcript removed while its conversation goes on is not made again part way through.
@Test(.timeLimit(.minutes(1))) func removedTranscriptIsGoneForItsWriter() async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  let store = keeping(in: state, logger: log.logger)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  await writer.flush()
  let path = transcriptPath(id, in: state)
  try FileManager.default.removeItem(atPath: path)

  writer.append(reply)
  writer.append(asked)
  await writer.flush()

  #expect(!FileManager.default.fileExists(atPath: path))
  #expect(
    log.lines("tui_transcript_write_failed") == [
      ["conversation": "\(id)", "reason": "transcripts/\(id).jsonl is gone"]
    ])
}

/// A conversation idle for longer than the retention period keeps its transcript while its writer lives, and loses
/// it to the next prune once the writer is released.
@Test(.timeLimit(.minutes(1))) func pruneLeavesATranscriptAWriterHolds() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  var writer: TranscriptWriter? = try store.writer(for: id)
  writer?.append(asked)
  await writer?.flush()
  let path = transcriptPath(id, in: state)
  try setModified(path, to: Date().addingTimeInterval(-31 * 86_400))

  #expect(store.prune(now: Date()) == 0)
  #expect(try store.load(id).history == [asked])

  writer = nil
  #expect(store.prune(now: Date()) == 1)
  #expect(!FileManager.default.fileExists(atPath: path))
}

@Test(.timeLimit(.minutes(1))) func hardLinkIsRefused() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept([asked], in: store, of: state)
  let other = UUID().uuidString
  try #require(link(transcriptPath(id, in: state), transcriptPath(other, in: state)) == 0)

  for name in [id, other] {
    let refusal = TranscriptError.unsafeFile("transcripts/\(name).jsonl has another name (a hard link)")
    #expect(throws: refusal) { try store.load(name) }
    #expect(throws: refusal) { try store.writer(for: name) }
  }
}

/// A pipe in a transcript's place is refused without waiting for a writer or a reader, and is not pruned.
@Test(.timeLimit(.minutes(1))) func pipeIsRefused() throws {
  let state = try TemporaryDirectory()
  try #require(mkdir(state.file("transcripts"), 0o700) == 0)
  let id = UUID().uuidString
  try #require(mkfifo(transcriptPath(id, in: state), 0o600) == 0)
  let store = keeping(in: state)
  let refusal = TranscriptError.unsafeFile("transcripts/\(id).jsonl is not a regular file")

  #expect(throws: refusal) { try store.load(id) }
  #expect(throws: refusal) { try store.writer(for: id) }
  #expect(store.prune(now: Date.distantFuture) == 0)
}

/// The check every directory and file goes through, on what `fstat` could say of one another user owns, which no
/// test can make.
@Test(.timeLimit(.minutes(1))) func checkRefusesWhatIsNotThisUsersAlone() {
  func info(_ kind: mode_t, mode: mode_t = 0o600, owner: uid_t = geteuid(), links: nlink_t = 1) -> stat {
    var info = stat()
    info.st_mode = kind | mode
    info.st_uid = owner
    info.st_nlink = links
    return info
  }
  func refusal(_ info: stat, kind: mode_t = S_IFREG, mode: mode_t = 0o600) -> String? {
    TranscriptStore.refusal(of: info, "transcripts/x.jsonl", kind: kind, mode: mode, userID: geteuid())
  }

  #expect(refusal(info(S_IFREG)) == nil)
  #expect(refusal(info(S_IFREG, owner: geteuid() + 1)) == "transcripts/x.jsonl belongs to another user")
  #expect(refusal(info(S_IFREG, mode: 0o644)) == "transcripts/x.jsonl has mode 0644, not 0600")
  #expect(refusal(info(S_IFREG, links: 2)) == "transcripts/x.jsonl has another name (a hard link)")
  #expect(refusal(info(S_IFIFO)) == "transcripts/x.jsonl is not a regular file")
  #expect(refusal(info(S_IFDIR, mode: 0o700, links: 3), kind: S_IFDIR, mode: 0o700) == nil)
  #expect(
    refusal(info(S_IFDIR, mode: 0o700, owner: geteuid() + 1), kind: S_IFDIR, mode: 0o700)
      == "transcripts/x.jsonl belongs to another user")
}

/// What tells whether a held transcript is still the file its name names, and whether a transcript is past its
/// retention, on what `fstat` and `fstatat` could say: each runs again once the transcript is locked, which only a
/// race between two processes could make give another answer.
@Test(.timeLimit(.minutes(1))) func lockedTranscriptIsCheckedAgain() {
  func info(device: dev_t = 1, inode: ino_t = 2, links: nlink_t = 1, modified seconds: Int = 0) -> stat {
    var info = stat()
    info.st_dev = device
    info.st_ino = inode
    info.st_nlink = links
    info.st_mtimespec.tv_sec = seconds
    return info
  }

  #expect(TranscriptStore.isNamed(info(), by: info()))
  #expect(!TranscriptStore.isNamed(info(), by: nil))
  #expect(!TranscriptStore.isNamed(info(), by: info(inode: 3)))
  #expect(!TranscriptStore.isNamed(info(), by: info(device: 4)))
  #expect(!TranscriptStore.isNamed(info(links: 0), by: info()))
  let cutoff = Date(timeIntervalSince1970: 100)
  #expect(TranscriptStore.isExpired(info(modified: 99), before: cutoff))
  #expect(!TranscriptStore.isExpired(info(modified: 100), before: cutoff))
}

// MARK: withdrawn messages

/// A conversation resumed without the operator's messages that nothing answered keeps them out of its history
/// from then on, though they stay in the file.
@Test(.timeLimit(.minutes(1))) func withdrawnMessagesAreLeftOut() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let second = ModelMessage(role: .operator_, parts: [.text("and the other?")])
  let id = try await kept([asked, reply, asked, second], in: store, of: state)
  #expect(try store.load(id).endsUnanswered)

  let writer = try store.writer(for: id)
  writer.withdraw(2)
  writer.append(second)
  writer.append(reply)
  await writer.flush()

  let loaded = try store.load(id)
  #expect(loaded.history == [asked, reply, second, reply])
  #expect(!loaded.endsUnanswered)
  #expect(
    try kinds(in: transcriptPath(id, in: state)) == [
      "operator", "assistant", "operator", "operator", "withdrawn", "operator", "assistant",
    ])
}

/// A withdrawn line that does not follow as many of the operator's unanswered messages as it names was not written
/// by a writer.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ([asked, reply, asked], 0), ([asked, reply, asked], 2), ([asked, calls, answered], 1),
    ([asked, reply], 1),
  ])
func withdrawnLineThatFitsNothingIsDamaged(history: [ModelMessage], count: Int) async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = try await kept(history, in: store, of: state)
  let writer = try store.writer(for: id)
  writer.withdraw(count)
  await writer.flush()

  #expect(throws: TranscriptError.damaged(line: history.count + 1)) { try store.load(id) }
}

/// When the cut back cannot be flushed, nothing more of the conversation is kept.
@Test(.timeLimit(.minutes(1))) func failedCutStopsTheWriter() async throws {
  let state = try TemporaryDirectory()
  let log = CapturedLog()
  let store = keeping(in: state, logger: log.logger)
  let id = try await kept([asked, calls], in: store, of: state)
  let path = transcriptPath(id, in: state)

  // The cut's flush is the first.
  let writer = try keeping(in: state, logger: log.logger, flush: FailingFlush(failing: 1).flush).writer(
    for: id)
  writer.cutBack(to: try lineEnd(1, of: path))
  writer.append(reply)
  await writer.flush()

  #expect(
    log.lines("tui_transcript_write_failed") == [
      ["conversation": "\(id)", "reason": "transcripts/\(id).jsonl cannot be written"]
    ])
  #expect(try store.load(id).history == [asked])
}

/// A released writer keeps nothing given after it, and lets the transcript go.
@Test(.timeLimit(.minutes(1))) func releasedWriterKeepsNothingMore() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  writer.append(asked)
  await writer.release()
  writer.append(reply)
  await writer.flush()

  #expect(try store.load(id).history == [asked])
  _ = try store.writer(for: id)
}

// MARK: listing and retention

@Test(.timeLimit(.minutes(1))) func listIsNewestFirstWithTitles() async throws {
  let state = try TemporaryDirectory()
  let store = keeping(in: state)
  let now = Date(timeIntervalSince1970: 2_000_000_000)
  var ids: [String] = []
  for title in ["oldest", "middle", "newest"] {
    let id = UUID().uuidString
    let writer = try store.writer(for: id)
    writer.append(asked)
    writer.title(title)
    await writer.flush()
    ids.append(id)
  }
  try replaceContents(of: transcriptPath(ids[1], in: state), with: "damaged\n")
  for (index, id) in ids.enumerated() {
    try setModified(transcriptPath(id, in: state), to: now.addingTimeInterval(Double(index) * 60))
  }

  #expect(
    try store.list(limit: 2) == [
      TranscriptSummary(id: ids[2], title: "newest", lastWritten: now.addingTimeInterval(120)),
      TranscriptSummary(id: ids[1], title: nil, lastWritten: now.addingTimeInterval(60)),
    ])
  #expect(try store.list(limit: 20).map(\.id) == ids.reversed())
  #expect(try keeping(in: try TemporaryDirectory()).list(limit: 20) == [])
}

@Test(.timeLimit(.minutes(1))) func pruneDeletesOnlyOlderThanRetention() async throws {
  let state = try TemporaryDirectory()
  let store = TranscriptStore(
    stateDirectory: state.path, settings: TuiSettings(transcripts: .keep, retentionDays: 30),
    clock: ManualClock(1_000))
  let now = Date(timeIntervalSince1970: 2_000_000_000)
  let day: TimeInterval = 86_400
  var ages: [String: TimeInterval] = [:]
  for age in [31 * day, 30 * day, 29 * day, 0] {
    let id = try await kept([asked], in: store, of: state)
    try setModified(transcriptPath(id, in: state), to: now.addingTimeInterval(-age))
    ages[id] = age
  }
  let notes = state.file("transcripts/notes.txt")
  try replaceContents(of: notes, with: "mine")
  try setModified(notes, to: now.addingTimeInterval(-365 * day))

  #expect(store.prune(now: now) == 1)

  for (id, age) in ages {
    #expect(FileManager.default.fileExists(atPath: transcriptPath(id, in: state)) == (age <= 30 * day))
  }
  #expect(FileManager.default.fileExists(atPath: notes))
  #expect(store.prune(now: now) == 0)
}

@Test(.timeLimit(.minutes(1))) func offWritesNothing() async throws {
  let state = try TemporaryDirectory()
  let off = TranscriptStore(
    stateDirectory: state.path, settings: TuiSettings(transcripts: .off, retentionDays: 30),
    clock: ManualClock(1_000))
  let writer = try off.writer(for: UUID().uuidString)
  writer.append(asked)
  writer.route("quick")
  writer.title("nothing")
  await writer.flush()
  #expect(!FileManager.default.fileExists(atPath: state.file("transcripts")))

  // What was kept before is still pruned.
  let earlier = try await kept([asked], in: keeping(in: state), of: state)
  try setModified(transcriptPath(earlier, in: state), to: Date().addingTimeInterval(-31 * 86_400))
  #expect(off.prune(now: Date()) == 1)
  #expect(!FileManager.default.fileExists(atPath: transcriptPath(earlier, in: state)))
}

// MARK: secrets

/// The leak check of `nothingSecretLeavesTheMac`, the provider credential included, over the transcript the tui
/// kept of its session: the whole conversation, its last reply included, with every call and decision, the route
/// and the title.
@Test(.timeLimit(.minutes(1))) func noSecretsInTranscripts() async throws {
  let session = try await LeakySession.run()
  let transcripts = try session.transcripts
  try #require(transcripts.count == 1)
  let (name, transcript) = transcripts[0]
  let store = TranscriptStore(
    stateDirectory: session.scene.state.path, settings: TuiSettings(), clock: ManualClock(1_000))
  let loaded = try store.load(String(name.dropLast(".jsonl".count)))

  let last = try #require(session.requests.dropLast().last)
  #expect(loaded.history == last.messages + [ModelMessage(role: .assistant, parts: [.text("Done.")])])
  #expect(loaded.title == "Looking around")
  let kinds = try kinds(in: session.scene.state.file("transcripts/\(name)"))
  #expect(kinds.filter { $0 == "tool_call" }.count == 8)
  #expect(kinds.filter { $0 == "approval" }.count == 3)
  #expect(kinds.first == "route")
  session.expectNothingSecret(in: [("transcript", transcript)])
}

// MARK: settings

@Test(.timeLimit(.minutes(1))) func settingsDefaultWithoutAFile() throws {
  let state = try TemporaryDirectory()

  #expect(
    try TuiSettings.load(at: state.file("tui-settings.json"))
      == TuiSettings(transcripts: .keep, retentionDays: 30))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"transcripts": "off"}"#, TuiSettings(transcripts: .off, retentionDays: 30)),
    (#"{"retentionDays": 7}"#, TuiSettings(transcripts: .keep, retentionDays: 7)),
    (
      #"{"transcripts": "keep", "retentionDays": 3650}"#, TuiSettings(transcripts: .keep, retentionDays: 3650)
    ),
    (#"{"retentionDays": 1}"#, TuiSettings(transcripts: .keep, retentionDays: 1)),
    ("{}", TuiSettings(transcripts: .keep, retentionDays: 30)),
  ])
func settingsReadTheDocumentedFormat(text: String, settings: TuiSettings) throws {
  let state = try TemporaryDirectory()
  try write(text, to: state.file("tui-settings.json"), mode: 0o600)

  #expect(try TuiSettings.load(at: state.file("tui-settings.json")) == settings)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"retentionDays": 0}"#, "retentionDays must be a whole number of days from 1 to 3650"),
    (#"{"retentionDays": 3651}"#, "retentionDays must be a whole number of days from 1 to 3650"),
    (#"{"retentionDays": 1.5}"#, "retentionDays must be a whole number of days from 1 to 3650"),
    (#"{"retentionDays": "30"}"#, "retentionDays must be a whole number of days from 1 to 3650"),
    (#"{"transcripts": "Off"}"#, #"transcripts must be "keep" or "off""#),
    (#"{"transcripts": null}"#, #"transcripts must be "keep" or "off""#),
    (#"{"transcript": "off"}"#, #"expected an object with only "transcripts" and "retentionDays""#),
    ("[]", #"expected an object with only "transcripts" and "retentionDays""#),
    (#"{"transcripts": "off", "transcripts": "keep"}"#, "duplicate key"),
    ("not json", "not valid JSON"),
  ])
func settingsRefuseWhatTheyCannotMean(text: String, reason: String) throws {
  let state = try TemporaryDirectory()
  try write(text, to: state.file("tui-settings.json"), mode: 0o600)

  #expect(throws: TuiSettingsError.malformed(reason)) {
    try TuiSettings.load(at: state.file("tui-settings.json"))
  }
}

@Test(.timeLimit(.minutes(1))) func settingsFileFollowsTheOwnerRule() throws {
  let state = try TemporaryDirectory()
  let path = state.file("tui-settings.json")
  try write(#"{"transcripts": "off"}"#, to: path, mode: 0o644)
  #expect(throws: TuiSettingsError.unsafeFile("has mode 0644, not 0600")) { try TuiSettings.load(at: path) }

  try #require(chmod(path, 0o600) == 0)
  #expect(throws: TuiSettingsError.unsafeFile("belongs to another user")) {
    try TuiSettings.load(at: path, userID: geteuid() + 1)
  }

  let link = state.file("linked.json")
  try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: path)
  #expect(throws: TuiSettingsError.unsafeFile("not a regular file")) { try TuiSettings.load(at: link) }
  #expect(try TuiSettings.load(at: path).transcripts == .off)
}

// MARK: helpers

private let lookUp = ToolCall(
  id: "1", name: "getJob",
  input: .object(["job_id": .string("j/1"), "limit": .integer(9_007_199_254_740_993), "ratio": .number(-0.0)])
)

/// A thinking block, with the signature a provider needs to have it back unchanged, then the call.
private let thinkingThenCall = JSONValue.array([
  .object([
    "type": .string("thinking"), "thinking": .string("Look it up. é \u{9B}"),
    "signature": .string("EqQBCkgIARABGAIiQL0+/v8AAQID+fake=="),
  ]),
  .object(["type": .string("text"), "text": .string("Looking.")]),
  .object([
    "type": .string("tool_use"), "id": .string("1"), "name": .string("getJob"), "input": lookUp.input,
  ]),
])

private let textBlocks = JSONValue.array([
  .object(["type": .string("text"), "text": .string("Two jobs run.")])
])

private let asked = ModelMessage(role: .operator_, parts: [.text("what is running?")])
private let reply = ModelMessage(role: .assistant, parts: [.text("Nothing.")])
private let calls = ModelMessage(role: .assistant, parts: [.toolCall(lookUp)])
private let answered = ModelMessage(role: .operator_, parts: [result("1")])

private let otherCall = ToolCall(id: "2", name: "getPolicy", input: .object([:]))

/// The provider's own block for `call`.
private func useBlock(_ call: ToolCall) -> JSONValue {
  .object([
    "type": .string("tool_use"), "id": .string(call.id), "name": .string(call.name), "input": call.input,
  ])
}

private func result(_ id: String) -> ContentPart {
  .toolResult(id: id, content: #"{"state":"running"}"#, isError: false)
}

/// A store that keeps transcripts in `state`, as by default.
private func keeping(
  in state: TemporaryDirectory, logger: Logger = Logger(label: "test"),
  flush: @escaping @Sendable (Int32) -> Bool = { AuditJournal.flush($0) }
) -> TranscriptStore {
  TranscriptStore(
    stateDirectory: state.path, settings: TuiSettings(), clock: ManualClock(1_000), logger: logger,
    flush: flush)
}

/// A flush that fails its `failing`th call, counting from 1, and does the journal's for the others.
private final class FailingFlush: Sendable {
  private let failing: Int
  private let calls = Mutex(0)

  init(failing: Int) { self.failing = failing }

  @Sendable func flush(_ descriptor: Int32) -> Bool {
    let call = calls.withLock { calls in
      calls += 1
      return calls
    }
    return call != failing && AuditJournal.flush(descriptor)
  }
}

/// Writes `history` to a new transcript, as a conversation's `onAppend` would, and returns its id.
private func kept(
  _ history: [ModelMessage], in store: TranscriptStore, of state: TemporaryDirectory
) async throws -> String {
  let id = UUID().uuidString
  let writer = try store.writer(for: id)
  for message in history { writer.append(message) }
  await writer.flush()
  let path = transcriptPath(id, in: state)
  let written = try String(contentsOfFile: path, encoding: .utf8)
  await writer.release()
  // A release cuts off calls that still wait for their results, which some histories here end in.
  try replaceContents(of: path, with: written)
  return id
}

private func transcriptPath(_ id: String, in state: TemporaryDirectory) -> String {
  state.file("transcripts/\(id).jsonl")
}

/// The offset at which the first `count` lines of the file at `path` end.
private func lineEnd(_ count: Int, of path: String) throws -> Int {
  try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").prefix(count)
    .reduce(0) { $0 + $1.utf8.count + 1 }
}

/// The kind of each line of the transcript at `path`.
private func kinds(in path: String) throws -> [String] {
  try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map { line in
    guard case .string(let kind) = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["kind"]
    else {
      return ""
    }
    return kind
  }
}

/// A conversation with no tools on one route of `provider`.
private func converse(
  with provider: ScriptedProvider, id: String, onAppend: @escaping @Sendable (ModelMessage) -> Void
) throws -> Conversation {
  let config = RoutingConfig(
    routes: ["default": Route(name: "default", provider: "p", model: "m", effort: "low")],
    use: ["conversation": "default"])
  return try Conversation(
    system: "system", tools: [], router: Router(config: config, providers: ["p": provider]),
    permissions: PermissionEngine(rules: []), approver: Declining(), onAppend: onAppend, id: id)
}

private struct Declining: Approver {
  func approve(_ request: ApprovalRequest) async -> ApprovalDecision { .decline }
}

/// The assistant message for a call whose input nests `levels` objects, as the provider's stream assembler puts it
/// together; nil when the assembler refuses an input that deep.
private func deepMessage(levels: Int) throws -> ModelMessage? {
  var input = JSONValue.object([:])
  for _ in 1..<levels { input = .object(["a": input]) }
  let json = String(decoding: try input.encoded(), as: UTF8.self)
  let quoted = String(decoding: try JSONValue.string(json).encoded(), as: UTF8.self)
  var assembler = AnthropicStreamAssembler()
  var events: [ModelEvent] = []
  for (event, data) in [
    ("message_start", #"{"type":"message_start","message":{"usage":{}}}"#),
    (
      "content_block_start",
      #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"1","name":"getJob","input":{}}}"#
    ),
    (
      "content_block_delta",
      #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"#
        + quoted + "}}"
    ),
    ("content_block_stop", #"{"type":"content_block_stop","index":0}"#),
    ("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{}}"#),
    ("message_stop", #"{"type":"message_stop"}"#),
  ] {
    events += try assembler.take(ServerSentEvent(event: event, data: data))
  }
  guard case .toolCall(let call) = events.first, case .assistantContent(let provider, let content) = events[1]
  else { return nil }
  return ModelMessage(role: .assistant, parts: [.toolCall(call)], providerContent: [provider: content])
}

private func setModified(_ path: String, to date: Date) throws {
  try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
}

/// Replaces what the file at `path` holds, leaving its mode, or makes it with mode 0600.
private func replaceContents(of path: String, with text: String) throws {
  if !FileManager.default.fileExists(atPath: path) {
    try write(text, to: path, mode: 0o600)
    return
  }
  let file = try #require(FileHandle(forUpdatingAtPath: path))
  try file.truncate(atOffset: 0)
  try file.write(contentsOf: Data(text.utf8))
  try file.close()
}

private func write(_ text: String, to path: String, mode: Int) throws {
  try #require(FileManager.default.createFile(atPath: path, contents: Data(text.utf8)))
  try #require(chmod(path, mode_t(mode)) == 0)
}

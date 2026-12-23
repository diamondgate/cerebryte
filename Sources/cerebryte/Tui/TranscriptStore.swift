import CerebryteAgent
import CerebryteProtocol
import Darwin
import Foundation
import Logging
import Synchronization

/// Why a transcript cannot be kept or resumed.
enum TranscriptError: Error, Equatable {
  /// No transcript has this id.
  case notFound
  /// The directory or the file is not one only this user can use, for this reason: a symbolic link, another
  /// owner, a mode other than 0700 or 0600, another name, or one that cannot be opened.
  case unsafeFile(String)
  /// This line, counting from 1, is not one a writer writes, or its message cannot follow the ones before it. A last
  /// line cut short is damaged too.
  case damaged(line: Int)
  /// The last message asks for tools whose results were never written: the conversation stopped as they ran.
  case unfinished
}

/// A kept conversation, as a list of them shows it.
struct TranscriptSummary: Equatable, Sendable {
  var id: String
  /// The last title written, as written: text from a model, to be sanitized before it is shown. Nil when there is
  /// none, or the transcript does not load.
  var title: String?
  /// When it was last written to.
  var lastWritten: Date
}

/// A kept conversation, ready to resume.
struct LoadedTranscript: Equatable, Sendable {
  var id: String
  /// Every message, in order, as the conversation had it.
  var history: [ModelMessage]
  /// The routes switched to, in order; the conversation's is the last.
  var routes: [String]
  /// The last title written, as written: text from a model, to be sanitized before it is shown.
  var title: String?
  /// Whether the history ends in text of the operator's that nothing answered, which `Conversation` does not
  /// resume.
  var endsUnanswered: Bool
}

/// The conversations kept in the state directory's `transcripts` directory, one file of JSON lines each, named by
/// the conversation's id. The directory has mode 0700 and each file 0600, both this user's; anything else there is
/// refused. Nothing goes in but what a writer is given: no path, and no key, signature or credential, which no
/// message holds.
///
/// `list`, `load` and `prune` block on the file system, so a caller runs them off Swift's shared pool, as
/// `Blocking.run` does. A writer writes on a queue of its own.
final class TranscriptStore: Sendable {
  static let directoryName = "transcripts"
  /// More than any history a provider would take back in one request.
  static let sizeLimit = 64 << 20

  private let directory: TranscriptDirectory
  private let settings: TuiSettings
  private let clock: any WallClock
  private let logger: Logger

  /// - Parameters:
  ///   - clock: what each line's time is read from.
  ///   - userID: whose the directory and its files must be.
  init(
    stateDirectory: String, settings: TuiSettings, clock: any WallClock,
    logger: Logger = Logger(label: "cerebryte"), userID: uid_t = geteuid()
  ) {
    directory = TranscriptDirectory(path: "\(stateDirectory)/\(Self.directoryName)", userID: userID)
    self.settings = settings
    self.clock = clock
    self.logger = logger
  }

  /// The writer for the conversation `conversationID`, which adds to its transcript if it has one. When
  /// transcripts are off, it writes nothing.
  func writer(for conversationID: String) throws(TranscriptError) -> TranscriptWriter {
    guard settings.transcripts == .keep else { return TranscriptWriter() }
    guard Self.isConversationID(conversationID) else { throw .unsafeFile("not a conversation id") }
    let name = Self.fileName(conversationID)
    let exists = try checked { () throws(Refusal) -> Bool in
      guard let opened = try directory.openDirectory(creating: false) else { return false }
      defer { close(opened) }
      guard let file = try directory.openTranscript(name, in: opened, flags: O_RDONLY) else { return false }
      close(file.descriptor)
      return true
    }
    return TranscriptWriter(
      destination: .init(
        directory: directory, fileName: name, conversationID: conversationID, clock: clock, logger: logger),
      mustCreate: !exists)
  }

  /// The `limit` transcripts written to last, newest first.
  func list(limit: Int) throws(TranscriptError) -> [TranscriptSummary] {
    let found = try checked { () throws(Refusal) -> [(id: String, lastWritten: Date)] in
      guard let opened = try directory.openDirectory(creating: false) else { return [] }
      defer { close(opened) }
      return try directory.names().compactMap { name in
        guard let id = Self.conversationID(inFileName: name), let info = directory.info(of: name, in: opened)
        else { return nil }
        return (id: id, lastWritten: Self.lastWritten(info))
      }
    }
    return found.sorted { ($0.lastWritten, $0.id) > ($1.lastWritten, $1.id) }.prefix(max(0, limit)).map {
      TranscriptSummary(id: $0.id, title: (try? load($0.id))?.title, lastWritten: $0.lastWritten)
    }
  }

  /// The transcript of the conversation `id`, refused unless every line of it reads and its history is one a
  /// conversation could have had.
  func load(_ id: String) throws(TranscriptError) -> LoadedTranscript {
    guard Self.isConversationID(id) else { throw .notFound }
    let contents = try checked { () throws(Refusal) -> Data? in
      guard let opened = try directory.openDirectory(creating: false) else { return nil }
      defer { close(opened) }
      let name = Self.fileName(id)
      guard let file = try directory.openTranscript(name, in: opened, flags: O_RDONLY) else { return nil }
      defer { close(file.descriptor) }
      return try directory.contents(of: file.descriptor, name, limit: Self.sizeLimit)
    }
    guard let contents else { throw .notFound }
    return try Self.transcript(id, from: contents)
  }

  /// Deletes every transcript not written to for longer than the retention period before `now`, whether
  /// transcripts are kept or off, and returns how many. Only this user's regular files named as transcripts are.
  func prune(now: Date) -> Int {
    let cutoff = now.addingTimeInterval(-Double(settings.retentionDays) * 86_400)
    do throws(Refusal) {
      guard let opened = try directory.openDirectory(creating: false) else { return 0 }
      defer { close(opened) }
      var removed = 0
      for name in try directory.names() where Self.conversationID(inFileName: name) != nil {
        guard let info = directory.info(of: name, in: opened), info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == directory.userID, Self.lastWritten(info) < cutoff
        else { continue }
        if unlinkat(opened, name, 0) == 0 { removed += 1 }
      }
      return removed
    } catch {
      logger.warning("tui_transcripts_not_pruned", metadata: ["reason": "\(error.reason)"])
      return 0
    }
  }

  private func checked<Value>(_ body: () throws(Refusal) -> Value) throws(TranscriptError) -> Value {
    do {
      return try body()
    } catch {
      throw .unsafeFile(error.reason)
    }
  }

  /// Only the ids conversations are given: a UUID as Foundation spells it, which names nothing outside the
  /// directory.
  private static func isConversationID(_ id: String) -> Bool {
    UUID(uuidString: id)?.uuidString == id
  }

  private static func fileName(_ id: String) -> String { "\(id).jsonl" }

  private static func conversationID(inFileName name: String) -> String? {
    guard name.hasSuffix(".jsonl") else { return nil }
    let id = String(name.dropLast(".jsonl".count))
    return isConversationID(id) ? id : nil
  }

  private static func lastWritten(_ info: stat) -> Date {
    Date(
      timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
        + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
  }

  private static func transcript(_ id: String, from contents: Data) throws(TranscriptError)
    -> LoadedTranscript
  {
    // Every line ends in a newline, so the last piece is empty; anything else there was cut short.
    let pieces = contents.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
    guard pieces.count > 1, pieces.last?.isEmpty == true else { throw .damaged(line: pieces.count) }
    var loaded = LoadedTranscript(id: id, history: [], routes: [], title: nil, endsUnanswered: false)
    var messageLines: [Int] = []
    for (index, piece) in pieces.dropLast().enumerated() {
      guard let line = TranscriptLine.decoded(Data(piece)) else { throw .damaged(line: index + 1) }
      switch line.event {
      case .message(let message):
        loaded.history.append(message)
        messageLines.append(index + 1)
      case .route(let name): loaded.routes.append(name)
      case .title(let title): loaded.title = title
      case .toolCall, .approval: break
      }
    }
    loaded.endsUnanswered = try endsUnanswered(loaded.history, lines: messageLines)
    return loaded
  }

  /// Whether `history`, whose messages are on `lines`, ends in operator text that nothing answered; refused unless
  /// it is one a conversation could have had. As `Conversation` requires of a history it resumes: it starts with
  /// the operator; tool calls are only in the model's messages, each id once in one; each result is the operator's
  /// and answers a call of the message just before it, once; and every call is answered by the next message. Unlike
  /// it, this refuses two results for one call.
  private static func endsUnanswered(_ history: [ModelMessage], lines: [Int]) throws(TranscriptError) -> Bool
  {
    var unanswered: Set<[Unicode.Scalar]> = []
    for (message, line) in zip(history, lines) {
      guard line != lines.first || message.role == .operator_,
        message.role == .assistant || !message.parts.isEmpty
      else { throw .damaged(line: line) }
      var calls: Set<[Unicode.Scalar]> = []
      var results: Set<[Unicode.Scalar]> = []
      for part in message.parts {
        switch part {
        case .text:
          break
        case .toolCall(let call):
          guard message.role == .assistant, calls.insert(Array(call.id.unicodeScalars)).inserted else {
            throw .damaged(line: line)
          }
        case .toolResult(let id, _, _):
          let answered = Array(id.unicodeScalars)
          guard message.role == .operator_, unanswered.contains(answered), results.insert(answered).inserted
          else {
            throw .damaged(line: line)
          }
        }
      }
      guard unanswered.isSubset(of: results) else { throw .damaged(line: line) }
      unanswered = calls
    }
    guard unanswered.isEmpty else { throw .unfinished }
    guard let last = history.last, last.role == .operator_ else { return false }
    return last.parts.contains { part in
      if case .text = part { true } else { false }
    }
  }
}

/// Writes one conversation's transcript, a line for each thing it is given, in order, each on disk before the
/// next. Lines are written on a queue of the writer's own, so giving one never blocks: a conversation's `onAppend`
/// can call ``append(_:)``. A line that cannot be written, or would not load back as itself, is logged as
/// `tui_transcript_write_failed`, and then nothing more of the conversation is kept, so that what is on disk stays a
/// history that loads.
final class TranscriptWriter: Sendable {
  fileprivate struct Destination: Sendable {
    let directory: TranscriptDirectory
    let fileName: String
    let conversationID: String
    let clock: any WallClock
    let logger: Logger
  }

  private struct State {
    /// Whether the next line makes the file: true until the first is written to a transcript that had none.
    var mustCreate: Bool
    var stopped = false
  }

  /// Nil when transcripts are off.
  private let destination: Destination?
  private let state: Mutex<State>
  /// Opening, writing and syncing block, so they run here and never on a thread of Swift's shared pool. Being
  /// serial, it writes one line at a time, in order.
  private let writing = DispatchQueue(label: "cerebryte.tui.transcript")

  /// One that writes nothing.
  fileprivate init() {
    destination = nil
    state = Mutex(State(mustCreate: false))
  }

  fileprivate init(destination: Destination, mustCreate: Bool) {
    self.destination = destination
    state = Mutex(State(mustCreate: mustCreate))
  }

  /// A message of the conversation's history: the operator's text, the model's message exactly as the provider
  /// gave it, or the results the model was sent.
  func append(_ message: ModelMessage) { write(.message(message)) }

  /// A call that started to run, as the model gave it.
  func toolCall(_ call: ToolCall) { write(.toolCall(call)) }

  /// The operator's answer about `call`.
  func approval(_ decision: ApprovalDecision, for call: ToolCall) {
    write(.approval(decision, callID: call.id, tool: call.name))
  }

  /// The conversation now answers on the route `name`.
  func route(_ name: String) { write(.route(name)) }

  func title(_ title: String) { write(.title(title)) }

  /// Returns once every line given before is on disk or refused.
  func flush() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      writing.async { continuation.resume() }
    }
  }

  private func write(_ event: TranscriptLine.Event) {
    guard let destination else { return }
    let line = TranscriptLine(
      time: Int64(destination.clock.now().timeIntervalSince1970.rounded(.down)), event: event)
    writing.async { self.writeNow(line, to: destination) }
  }

  private func writeNow(_ line: TranscriptLine, to destination: Destination) {
    guard let mustCreate = state.withLock({ $0.stopped ? nil : $0.mustCreate }) else { return }
    do throws(Refusal) {
      guard let data = line.encoded() else {
        throw Refusal("a line would not load back: it is nested too deeply or not JSON")
      }
      try destination.directory.append(data, to: destination.fileName, creating: mustCreate)
      state.withLock { $0.mustCreate = false }
    } catch {
      state.withLock { $0.stopped = true }
      destination.logger.warning(
        "tui_transcript_write_failed",
        metadata: ["conversation": "\(destination.conversationID)", "reason": "\(error.reason)"])
    }
  }
}

/// Why the transcripts directory, or a file in it, cannot be used.
private struct Refusal: Error {
  let reason: String

  init(_ reason: String) { self.reason = reason }
}

/// The transcripts directory. Each use opens it anew, without following a symbolic link, checks it, and reaches
/// its files through that descriptor, so that the checks hold for what is read and written.
private struct TranscriptDirectory: Sendable {
  let path: String
  /// Whose the directory and its files must be.
  let userID: uid_t

  /// The directory, open, or nil when there is none and `creating` is false. The caller closes it.
  func openDirectory(creating: Bool) throws(Refusal) -> Int32? {
    var made = false
    if creating {
      made = mkdir(path, 0o700) == 0
      guard made || errno == EEXIST else { throw Refusal("transcripts cannot be made") }
    }
    let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else {
      let failure = errno
      if failure == ENOENT && !creating { return nil }
      var info = stat()
      if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFLNK {
        throw Refusal("transcripts is a symbolic link")
      }
      throw Refusal(failure == ENOTDIR ? "transcripts is not a directory" : "transcripts cannot be opened")
    }
    do throws(Refusal) {
      // The umask can only clear bits; fchmod makes the mode exactly 0700 whatever it is.
      if made, fchmod(descriptor, 0o700) != 0 { throw Refusal("transcripts cannot be made") }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else { throw Refusal("transcripts cannot be opened") }
      try check(info, "transcripts", kind: S_IFDIR, mode: 0o700)
      return descriptor
    } catch {
      close(descriptor)
      throw error
    }
  }

  /// The transcript `name` in the open directory `directory`, opened with `flags` and checked, and what `fstat`
  /// says of it; nil when there is none. With `O_CREAT` it is made with mode 0600. The caller closes it.
  func openTranscript(
    _ name: String, in directory: Int32, flags: Int32
  ) throws(Refusal) -> (descriptor: Int32, info: stat)? {
    let subject = "transcripts/\(name)"
    // O_NONBLOCK: opening a pipe that nothing reads or writes would otherwise wait.
    let descriptor = openat(directory, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      switch errno {
      case ENOENT: return nil
      case ELOOP: throw Refusal("\(subject) is a symbolic link")
      case EEXIST: throw Refusal("\(subject) was made by something else")
      default: throw Refusal("\(subject) cannot be opened")
      }
    }
    do throws(Refusal) {
      if flags & O_CREAT != 0, fchmod(descriptor, 0o600) != 0 { throw Refusal("\(subject) cannot be made") }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else { throw Refusal("\(subject) cannot be opened") }
      try check(info, subject, kind: S_IFREG, mode: 0o600)
      return (descriptor, info)
    } catch {
      close(descriptor)
      throw error
    }
  }

  /// Adds `line` to the transcript `name` with one write, and flushes it to disk; or throws and leaves the file as
  /// it was. With `creating`, the transcript must not exist yet.
  func append(_ line: Data, to name: String, creating: Bool) throws(Refusal) {
    guard let directory = try openDirectory(creating: creating) else { throw Refusal("transcripts is gone") }
    defer { close(directory) }
    let flags = O_WRONLY | O_APPEND | (creating ? O_CREAT | O_EXCL : 0)
    guard let file = try openTranscript(name, in: directory, flags: flags) else {
      throw Refusal("transcripts/\(name) is gone")
    }
    defer { close(file.descriptor) }
    var written: Int
    repeat {
      written = line.withUnsafeBytes { write(file.descriptor, $0.baseAddress, $0.count) }
    } while written < 0 && errno == EINTR
    guard written == line.count, fsync(file.descriptor) == 0 else {
      // A line cut short would leave the transcript damaged.
      _ = ftruncate(file.descriptor, file.info.st_size)
      throw Refusal("transcripts/\(name) cannot be written")
    }
    // So is the new file's name.
    if creating, fsync(directory) != 0 { throw Refusal("transcripts cannot be written") }
  }

  /// Everything in the open file `descriptor`, refused when it is longer than `limit` bytes.
  func contents(of descriptor: Int32, _ name: String, limit: Int) throws(Refusal) -> Data {
    var contents = Data()
    var buffer = [UInt8](repeating: 0, count: 1 << 16)
    while true {
      let count = read(descriptor, &buffer, buffer.count)
      if count == 0 { return contents }
      guard count > 0 else {
        guard errno == EINTR else { throw Refusal("transcripts/\(name) cannot be read") }
        continue
      }
      contents.append(contentsOf: buffer[0..<count])
      guard contents.count <= limit else {
        throw Refusal("transcripts/\(name) is longer than \(limit) bytes")
      }
    }
  }

  /// The names in the directory. Each is then reached through a checked descriptor, never by this path.
  func names() throws(Refusal) -> [String] {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: path)
    } catch {
      throw Refusal("transcripts cannot be read")
    }
  }

  /// What `lstat` says of `name` in the open directory `directory`; nil when it cannot.
  func info(of name: String, in directory: Int32) -> stat? {
    var info = stat()
    return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
  }

  /// Refuses what `info` describes unless it is of `kind`, this user's, of exactly `mode`, and a file with no
  /// other name.
  private func check(_ info: stat, _ subject: String, kind: mode_t, mode: mode_t) throws(Refusal) {
    guard info.st_mode & S_IFMT == kind else {
      throw Refusal("\(subject) is not a \(kind == S_IFDIR ? "directory" : "regular file")")
    }
    guard info.st_uid == userID else { throw Refusal("\(subject) belongs to another user") }
    let actual = info.st_mode & 0o7777
    guard actual == mode else { throw Refusal("\(subject) has mode \(octal(actual)), not \(octal(mode))") }
    guard kind == S_IFDIR || info.st_nlink == 1 else {
      throw Refusal("\(subject) has another name (a hard link)")
    }
  }
}

/// One line of a transcript, with the time it was written. Every key and every kind is spelled out here, as in
/// HistoryCoding, so that renaming a case cannot change what is already on disk.
private struct TranscriptLine: Codable, Equatable {
  enum Event: Equatable {
    /// Written as `operator`, `assistant` or `tool_result`, by what the message holds.
    case message(ModelMessage)
    case toolCall(ToolCall)
    case approval(ApprovalDecision, callID: String, tool: String)
    case route(String)
    case title(String)
  }

  /// Unix seconds.
  var time: Int64
  var event: Event

  private enum CodingKeys: String, CodingKey {
    case kind, time, message, id, name, input, decision, route, title
  }

  private static let decisions: [(name: String, decision: ApprovalDecision)] = [
    ("once", .once), ("session", .session(exactArguments: false)),
    ("session_exact_arguments", .session(exactArguments: true)), ("decline", .decline),
  ]

  init(time: Int64, event: Event) {
    self.time = time
    self.event = event
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    func string(_ key: CodingKeys) throws -> String { try container.decode(String.self, forKey: key) }
    func corrupted(_ key: CodingKeys) -> DecodingError {
      DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "not a transcript line")
    }
    time = try container.decode(Int64.self, forKey: .time)
    let kind = try string(.kind)
    switch kind {
    case "operator", "assistant", "tool_result":
      let message = try container.decode(ModelMessage.self, forKey: .message)
      guard Self.kind(of: message) == kind else { throw corrupted(.kind) }
      event = .message(message)
    case "tool_call":
      event = .toolCall(
        ToolCall(
          id: try string(.id), name: try string(.name),
          input: try container.decode(JSONValue.self, forKey: .input)
        ))
    case "approval":
      let name = try string(.decision)
      guard let decision = Self.decisions.first(where: { $0.name == name })?.decision else {
        throw corrupted(.decision)
      }
      event = .approval(decision, callID: try string(.id), tool: try string(.name))
    case "route": event = .route(try string(.route))
    case "title": event = .title(try string(.title))
    default: throw corrupted(.kind)
    }
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(time, forKey: .time)
    switch event {
    case .message(let message):
      try container.encode(Self.kind(of: message), forKey: .kind)
      try container.encode(message, forKey: .message)
    case .toolCall(let call):
      try container.encode("tool_call", forKey: .kind)
      try container.encode(call.id, forKey: .id)
      try container.encode(call.name, forKey: .name)
      try container.encode(call.input, forKey: .input)
    case .approval(let decision, let callID, let tool):
      try container.encode("approval", forKey: .kind)
      try container.encode(Self.decisions.first { $0.decision == decision }?.name, forKey: .decision)
      try container.encode(callID, forKey: .id)
      try container.encode(tool, forKey: .name)
    case .route(let name):
      try container.encode("route", forKey: .kind)
      try container.encode(name, forKey: .route)
    case .title(let title):
      try container.encode("title", forKey: .kind)
      try container.encode(title, forKey: .title)
    }
  }

  /// The line written to a transcript, newline included; nil when it would not load back as this very line, as
  /// one nested too deeply for a reader would not.
  func encoded() -> Data? {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let json = try? encoder.encode(self) else { return nil }
    let line = Data(String(decoding: json, as: UTF8.self).terminalSafeJSON.utf8)
    guard Self.decoded(line) == self else { return nil }
    return line + Data("\n".utf8)
  }

  static func decoded(_ line: Data) -> TranscriptLine? {
    try? JSONDecoder().decode(TranscriptLine.self, from: line)
  }

  /// A history message's kind of line: results alone are `tool_result`, the rest of the operator's `operator`.
  private static func kind(of message: ModelMessage) -> String {
    switch message.role {
    case .assistant: return "assistant"
    case .operator_:
      let isResults =
        !message.parts.isEmpty
        && message.parts.allSatisfy { part in
          if case .toolResult = part { true } else { false }
        }
      return isResults ? "tool_result" : "operator"
    }
  }
}

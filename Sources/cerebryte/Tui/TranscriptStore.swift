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
  /// Another writer, in this process or another, holds the transcript.
  case inUse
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
  /// Set when the file ends in calls whose results were never written, as when a signal ended the client while
  /// their tools ran. The rest is loaded without the message that asks for them or anything written after it.
  var cut: Cut?

  struct Cut: Equatable, Sendable {
    /// The bytes the file is to be cut to before anything is added to it.
    var end: Int
    /// The messages the history was loaded without.
    var messages: [ModelMessage]
  }
}

/// The conversations kept in the state directory's `transcripts` directory, one file of JSON lines each, named by
/// the conversation's id. The directory has mode 0700 and each file 0600, both this user's; anything else there is
/// refused. Nothing goes in but what a writer is given: no path, and no key, signature or credential, which no
/// message holds.
///
/// `writer(for:)`, `list`, `load` and `prune` block on the file system, so a caller runs them off Swift's shared
/// pool, as `Blocking.run` does. A writer writes on a queue of its own.
final class TranscriptStore: Sendable {
  static let directoryName = "transcripts"
  /// More than any history a provider would take back in one request.
  static let sizeLimit = 64 << 20

  private let directory: TranscriptDirectory
  private let settings: TuiSettings
  private let clock: any WallClock
  private let logger: Logger
  private let flush: @Sendable (Int32) -> Bool

  /// - Parameters:
  ///   - clock: what each line's time is read from.
  ///   - userID: whose the directory and its files must be.
  ///   - flush: what flushes each line, and the directory of a new transcript, to disk. Tests stand in for it to fail
  ///     part way.
  init(
    stateDirectory: String, settings: TuiSettings, clock: any WallClock,
    logger: Logger = Logger(label: "cerebryte"), userID: uid_t = geteuid(),
    flush: @escaping @Sendable (Int32) -> Bool = { AuditJournal.flush($0) }
  ) {
    directory = TranscriptDirectory(path: "\(stateDirectory)/\(Self.directoryName)", userID: userID)
    self.settings = settings
    self.clock = clock
    self.logger = logger
    self.flush = flush
  }

  /// The writer for the conversation `conversationID`, which adds to its transcript if it has one. When
  /// transcripts are off, it writes nothing. Refused as `inUse` while another writer holds the transcript.
  func writer(for conversationID: String) throws(TranscriptError) -> TranscriptWriter {
    guard settings.transcripts == .keep else { return TranscriptWriter() }
    guard Self.isConversationID(conversationID) else { throw .unsafeFile("not a conversation id") }
    let name = Self.fileName(conversationID)
    let held = try checked { () throws(Refusal) in try directory.hold(name) }
    return TranscriptWriter(
      destination: .init(
        directory: directory, fileName: name, conversationID: conversationID, clock: clock, flush: flush,
        logger: logger),
      held: held)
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
  /// transcripts are kept or off, and returns how many. Only this user's regular files named as transcripts are,
  /// and none that a writer holds.
  func prune(now: Date) -> Int {
    let cutoff = now.addingTimeInterval(-Double(settings.retentionDays) * 86_400)
    do throws(Refusal) {
      guard let opened = try directory.openDirectory(creating: false) else { return 0 }
      defer { close(opened) }
      var removed = 0
      for name in try directory.names() where Self.conversationID(inFileName: name) != nil {
        guard let info = directory.info(of: name, in: opened), info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == directory.userID, Self.isExpired(info, before: cutoff)
        else { continue }
        if directory.removeUnlessHeld(name, in: opened, identifiedBy: info, expiredBefore: cutoff) {
          removed += 1
        }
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
      throw error.error ?? .unsafeFile(error.reason)
    }
  }

  /// Whether `opened`, what `fstat` says of an open transcript, is still the file its name names, as `named`, what
  /// `fstatat` says of that name, describes: nil when there is none.
  static func isNamed(_ opened: stat, by named: stat?) -> Bool {
    guard let named else { return false }
    return opened.st_nlink > 0 && named.st_dev == opened.st_dev && named.st_ino == opened.st_ino
  }

  /// Whether what `info` describes was last written to before `cutoff`.
  static func isExpired(_ info: stat, before cutoff: Date) -> Bool {
    lastWritten(info) < cutoff
  }

  /// Whether `message` is text of the operator's alone, which waits for an answer when nothing follows it.
  static func isOperatorText(_ message: ModelMessage) -> Bool {
    message.role == .operator_ && !message.parts.isEmpty
      && message.parts.allSatisfy { part in
        if case .text = part { true } else { false }
      }
  }

  /// Why what `info` describes cannot be the transcripts directory or a transcript, named `subject`; nil when it
  /// can: it must be of `kind`, `userID`'s, of exactly `mode`, and a file with no other name.
  static func refusal(of info: stat, _ subject: String, kind: mode_t, mode: mode_t, userID: uid_t) -> String?
  {
    guard info.st_mode & S_IFMT == kind else {
      return "\(subject) is not a \(kind == S_IFDIR ? "directory" : "regular file")"
    }
    guard info.st_uid == userID else { return "\(subject) belongs to another user" }
    let actual = info.st_mode & 0o7777
    guard actual == mode else { return "\(subject) has mode \(octal(actual)), not \(octal(mode))" }
    guard kind == S_IFDIR || info.st_nlink == 1 else { return "\(subject) has another name (a hard link)" }
    return nil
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
    var messageLines: [(number: Int, offset: Int)] = []
    for (index, piece) in pieces.dropLast().enumerated() {
      guard let line = TranscriptLine.decoded(Data(piece)) else { throw .damaged(line: index + 1) }
      switch line.event {
      case .message(let message):
        loaded.history.append(message)
        messageLines.append((index + 1, piece.startIndex - contents.startIndex))
      case .route(let name): loaded.routes.append(name)
      case .title(let title): loaded.title = title
      case .withdrawn(let count):
        guard count > 0, count <= loaded.history.count,
          loaded.history.suffix(count).allSatisfy(Self.isOperatorText)
        else { throw .damaged(line: index + 1) }
        loaded.history.removeLast(count)
        messageLines.removeLast(count)
      case .toolCall, .approval: break
      }
    }
    if let unanswered = try endsUnanswered(loaded.history, lines: messageLines.map(\.number)) {
      loaded.endsUnanswered = unanswered
    } else if let asking = messageLines.last {
      // As a writer's release cuts it: every message before the one that asks has its results.
      let whole = loaded.history
      loaded = try transcript(id, from: contents.prefix(asking.offset))
      loaded.cut = .init(end: asking.offset, messages: Array(whole.dropFirst(loaded.history.count)))
    }
    return loaded
  }

  /// Whether `history`, whose messages are on `lines`, ends in operator text that nothing answered, or nil when its
  /// last message's calls have no results; refused unless it is one a conversation could have had. As
  /// `Conversation` requires of a history it resumes: it starts with the operator; tool calls are only in the
  /// model's messages; each result is the operator's and answers a call of the message just before it, once; and
  /// every call but the last message's is answered by the next message. Unlike it, this refuses two
  /// results for one call, and an id that two calls have, in one message or two; and since what a provider is sent
  /// back of a message is its own content, refused too is content that says otherwise than the parts: see
  /// `agrees(_:)`.
  private static func endsUnanswered(_ history: [ModelMessage], lines: [Int]) throws(TranscriptError) -> Bool?
  {
    var unanswered: Set<[Unicode.Scalar]> = []
    var called: Set<[Unicode.Scalar]> = []
    for (message, line) in zip(history, lines) {
      guard line != lines.first || message.role == .operator_,
        message.role == .assistant || !message.parts.isEmpty, agrees(message)
      else { throw .damaged(line: line) }
      var calls: Set<[Unicode.Scalar]> = []
      var results: Set<[Unicode.Scalar]> = []
      for part in message.parts {
        switch part {
        case .text:
          break
        case .toolCall(let call):
          let id = Array(call.id.unicodeScalars)
          guard message.role == .assistant, called.insert(id).inserted else { throw .damaged(line: line) }
          calls.insert(id)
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
    guard unanswered.isEmpty else { return nil }
    guard let last = history.last, last.role == .operator_ else { return false }
    return last.parts.contains { part in
      if case .text = part { true } else { false }
    }
  }

  /// Whether `message`'s own content from each provider says what its parts say: the operator's messages have none,
  /// and each of the model's is a list of blocks whose `tool_use` blocks are its calls, in order, each with the same
  /// id, name and input. A provider sends that content back in place of the parts, so content with a call the parts
  /// lack would be sent with no result for it, and refused.
  private static func agrees(_ message: ModelMessage) -> Bool {
    guard message.role == .assistant else { return message.providerContent.isEmpty }
    let calls = message.parts.compactMap { part in
      if case .toolCall(let call) = part { call } else { nil }
    }
    return message.providerContent.values.allSatisfy { content in
      guard case .array(let blocks) = content else { return false }
      var used: [ToolCall] = []
      for block in blocks {
        guard case .object(let members) = block else { return false }
        guard members["type"] == .string("tool_use") else { continue }
        guard case .string(let id) = members["id"], case .string(let name) = members["name"],
          let input = members["input"]
        else { return false }
        used.append(ToolCall(id: id, name: name, input: input))
      }
      return used == calls
    }
  }
}

/// Writes one conversation's transcript, a line for each thing it is given, in order, each on disk before the
/// next. Lines are written on a queue of the writer's own, so giving one never blocks: a conversation's `onAppend`
/// can call ``append(_:)``.
///
/// From its first line, or from when it is made for a transcript there already is, until it is released, the
/// writer holds the transcript open under an exclusive lock, so that no other writer, in this process or another,
/// adds to it meanwhile.
///
/// A line that cannot be written, or would not load back as itself, is logged as `tui_transcript_write_failed`, and
/// nothing more of the conversation is kept. The transcript is cut back to the end of its last line after which
/// every call has its results, so that it still loads; one this writer made and kept nothing of is removed.
final class TranscriptWriter: Sendable {
  fileprivate struct Destination: Sendable {
    let directory: TranscriptDirectory
    let fileName: String
    let conversationID: String
    let clock: any WallClock
    let flush: @Sendable (Int32) -> Bool
    let logger: Logger
  }

  /// The transcript as a writer holds it.
  fileprivate struct Held {
    /// Open for appending, and locked.
    var descriptor: Int32
    /// Whether this writer made it.
    var made: Bool
    /// The end of the last line after which no call waits for its results: where a failure cuts the file back to.
    var answeredEnd: off_t
    /// Whether the last message written asks for tools whose results are not written yet.
    var awaitingResults = false
  }

  private struct State {
    /// Nil until the first line makes the transcript, and once the writer has stopped.
    var held: Held?
    var stopped: Bool
  }

  /// Nil when transcripts are off.
  private let destination: Destination?
  private let state: Mutex<State>
  /// Opening, locking, writing and syncing block, so they run here and never on a thread of Swift's shared pool.
  /// Being serial, it writes one line at a time, in order.
  private let writing = DispatchQueue(label: "cerebryte.tui.transcript")

  /// One that writes nothing.
  fileprivate init() {
    destination = nil
    state = Mutex(State(held: nil, stopped: true))
  }

  /// - Parameter held: the transcript there already is, held; nil for one the first line makes.
  fileprivate init(destination: Destination, held: Held?) {
    self.destination = destination
    state = Mutex(State(held: held, stopped: false))
  }

  /// Releases the transcript's lock.
  deinit {
    state.withLock { state in
      if let held = state.held { unlockAndClose(held.descriptor) }
    }
  }

  /// A message of the conversation's history: the operator's text, the model's message exactly as the provider
  /// gave it, or the results the model was sent.
  func append(_ message: ModelMessage) { write(.message(message)) }

  /// A call that started to run, or that the operator answered about, as the model gave it.
  func toolCall(_ call: ToolCall) { write(.toolCall(call)) }

  /// The operator's answer about `call`.
  func approval(_ decision: ApprovalDecision, for call: ToolCall) {
    write(.approval(decision, callID: call.id, tool: call.name))
  }

  /// The conversation now answers on the route `name`.
  func route(_ name: String) { write(.route(name)) }

  func title(_ title: String) { write(.title(title)) }

  /// The last `count` messages, text of the operator's that nothing answered, are no longer the conversation's: it
  /// was resumed without them.
  func withdraw(_ count: Int) { write(.withdrawn(count)) }

  /// Cuts the transcript there already is to its first `end` bytes, before any line given after: see
  /// ``LoadedTranscript/cut``.
  func cutBack(to end: Int) {
    guard let destination else { return }
    writing.async {
      self.state.withLock { state in
        guard var held = state.held else { return }
        held.answeredEnd = off_t(end)
        state.held = held
        if ftruncate(held.descriptor, held.answeredEnd) != 0 || !destination.flush(held.descriptor) {
          Self.stop(&state, destination, "transcripts/\(destination.fileName) cannot be written")
        }
      }
    }
  }

  /// Returns once every line given before is on disk or refused.
  func flush() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      writing.async { continuation.resume() }
    }
  }

  /// Returns once every line given before is on disk or refused, and releases the transcript then: nothing given
  /// after is kept. Calls of the model's still waiting for their results, as at a quit that could not wait for them,
  /// are cut from it, as after a line that failed, so that it still loads; the audit journal keeps them.
  func release() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      writing.async {
        self.state.withLock { state in
          if let held = state.held {
            if held.awaitingResults, let destination = self.destination {
              destination.directory.release(
                held, afterFailureOf: destination.fileName, flush: destination.flush)
            } else {
              unlockAndClose(held.descriptor)
            }
          }
          state.held = nil
          state.stopped = true
        }
        continuation.resume()
      }
    }
  }

  private func write(_ event: TranscriptLine.Event) {
    guard let destination else { return }
    let line = TranscriptLine(
      time: Int64(destination.clock.now().timeIntervalSince1970.rounded(.down)), event: event)
    writing.async { self.writeNow(line, to: destination) }
  }

  private func writeNow(_ line: TranscriptLine, to destination: Destination) {
    state.withLock { state in
      guard !state.stopped else { return }
      do throws(Refusal) {
        guard let data = line.encoded() else {
          throw Refusal("a line would not load back: it is nested too deeply or not JSON")
        }
        if state.held == nil {
          state.held = try destination.directory.make(destination.fileName, flush: destination.flush)
        }
        guard var held = state.held else { return }
        let end = try destination.directory.append(
          data, to: held.descriptor, destination.fileName, flush: destination.flush)
        if case .message(let message) = line.event {
          held.awaitingResults =
            message.role == .assistant
            && message.parts.contains { part in
              if case .toolCall = part { true } else { false }
            }
        }
        if !held.awaitingResults { held.answeredEnd = end }
        state.held = held
      } catch {
        Self.stop(&state, destination, error.reason)
      }
    }
  }

  /// Gives the transcript up after a failure: nothing more of the conversation is kept.
  private static func stop(_ state: inout State, _ destination: Destination, _ reason: String) {
    if let held = state.held {
      destination.directory.release(held, afterFailureOf: destination.fileName, flush: destination.flush)
    }
    state.held = nil
    state.stopped = true
    destination.logger.warning(
      "tui_transcript_write_failed",
      metadata: ["conversation": "\(destination.conversationID)", "reason": "\(reason)"])
  }
}

/// Gives up the lock on a transcript, if `descriptor` holds it, then closes it. Closing alone would leave the lock
/// held while a child being started still has its copy of the descriptor, which it does until it execs.
private func unlockAndClose(_ descriptor: Int32) {
  flock(descriptor, LOCK_UN)
  close(descriptor)
}

/// Why the transcripts directory, or a file in it, cannot be used.
private struct Refusal: Error {
  let reason: String
  /// What the store throws for it; `unsafeFile` with the reason when nil.
  let error: TranscriptError?

  init(_ reason: String, as error: TranscriptError? = nil) {
    self.reason = reason
    self.error = error
  }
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
  /// says of it; nil when there is none. With `O_CREAT` it is made with mode 0600; with `O_EXLOCK`, locked as it is
  /// opened, and refused as in use while another writer holds it. The caller closes it.
  func openTranscript(
    _ name: String, in directory: Int32, flags: Int32
  ) throws(Refusal) -> (descriptor: Int32, info: stat)? {
    let subject = "transcripts/\(name)"
    // O_NONBLOCK: opening a pipe that nothing reads or writes would otherwise wait, and so would taking the lock
    // that `O_EXLOCK` asks for while another writer holds it.
    let descriptor = openat(directory, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else {
      let failure = errno
      if failure == ENOENT { return nil }
      if failure == EEXIST { throw Refusal("\(subject) was made by something else") }
      if failure == EWOULDBLOCK { throw Refusal("\(subject) is in use", as: .inUse) }
      let kind = info(of: name, in: directory).map { $0.st_mode & S_IFMT }
      if kind == S_IFLNK { throw Refusal("\(subject) is a symbolic link") }
      if let kind, kind != S_IFREG { throw Refusal("\(subject) is not a regular file") }
      throw Refusal("\(subject) cannot be opened")
    }
    do throws(Refusal) {
      if flags & O_CREAT != 0, fchmod(descriptor, 0o600) != 0 { throw Refusal("\(subject) cannot be made") }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else { throw Refusal("\(subject) cannot be opened") }
      try check(info, subject, kind: S_IFREG, mode: 0o600)
      return (descriptor, info)
    } catch {
      unlockAndClose(descriptor)
      throw error
    }
  }

  /// The transcript `name` there already is, held; nil when there is none. Refused as in use while another
  /// writer holds it.
  func hold(_ name: String) throws(Refusal) -> TranscriptWriter.Held? {
    guard let directory = try openDirectory(creating: false) else { return nil }
    defer { close(directory) }
    guard let file = try openTranscript(name, in: directory, flags: O_WRONLY | O_APPEND | O_EXLOCK) else {
      return nil
    }
    do throws(Refusal) {
      // Read once the lock is held: until then another writer could still have been adding to it, and a prune
      // removing it.
      var info = stat()
      guard fstat(file.descriptor, &info) == 0 else { throw Refusal("transcripts/\(name) cannot be opened") }
      guard TranscriptStore.isNamed(info, by: self.info(of: name, in: directory)) else {
        throw Refusal("transcripts/\(name) is gone", as: .notFound)
      }
      return TranscriptWriter.Held(descriptor: file.descriptor, made: false, answeredEnd: info.st_size)
    } catch {
      unlockAndClose(file.descriptor)
      throw error
    }
  }

  /// Makes the transcript `name`, which must not exist yet, and holds it: made and locked in one step, so that no
  /// prune or other writer takes it up between the two.
  func make(_ name: String, flush: (Int32) -> Bool) throws(Refusal) -> TranscriptWriter.Held {
    guard let directory = try openDirectory(creating: true) else {
      throw Refusal("transcripts cannot be made")
    }
    defer { close(directory) }
    let flags = O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_EXLOCK
    guard let file = try openTranscript(name, in: directory, flags: flags) else {
      throw Refusal("transcripts/\(name) cannot be made")
    }
    do throws(Refusal) {
      // So is the new file's name.
      guard flush(directory) else { throw Refusal("transcripts cannot be written") }
      return TranscriptWriter.Held(descriptor: file.descriptor, made: true, answeredEnd: 0)
    } catch {
      // Only while the name is still this file's.
      if TranscriptStore.isNamed(file.info, by: info(of: name, in: directory)) {
        unlinkat(directory, name, 0)
      }
      unlockAndClose(file.descriptor)
      throw error
    }
  }

  /// Adds `line` with one write to the transcript `name`, held open as `descriptor`, and flushes it to disk;
  /// returns the transcript's new end. Refused unless the directory and the file are still this user's alone and
  /// `name` still names the file.
  func append(
    _ line: Data, to descriptor: Int32, _ name: String, flush: (Int32) -> Bool
  ) throws(Refusal) -> off_t {
    let subject = "transcripts/\(name)"
    guard let directory = try openDirectory(creating: false) else { throw Refusal("transcripts is gone") }
    defer { close(directory) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw Refusal("\(subject) cannot be written") }
    guard TranscriptStore.isNamed(info, by: self.info(of: name, in: directory)) else {
      throw Refusal("\(subject) is gone")
    }
    try check(info, subject, kind: S_IFREG, mode: 0o600)
    var written: Int
    repeat {
      written = line.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    } while written < 0 && errno == EINTR
    guard written == line.count, flush(descriptor) else { throw Refusal("\(subject) cannot be written") }
    return info.st_size + off_t(line.count)
  }

  /// Leaves the transcript `name`, held as `held`, as one that loads after a line failed or with calls still waiting
  /// for their results, and releases it: cut back to its last answered end, or removed when this writer made it and
  /// kept nothing in it.
  func release(_ held: TranscriptWriter.Held, afterFailureOf name: String, flush: (Int32) -> Bool) {
    defer { unlockAndClose(held.descriptor) }
    var info = stat()
    guard fstat(held.descriptor, &info) == 0 else { return }
    if held.made && held.answeredEnd == 0 {
      guard let directory = try? openDirectory(creating: false) else { return }
      defer { close(directory) }
      // Only while the name is still this file's.
      if TranscriptStore.isNamed(info, by: self.info(of: name, in: directory)) {
        unlinkat(directory, name, 0)
      }
    } else if info.st_size > held.answeredEnd, ftruncate(held.descriptor, held.answeredEnd) == 0 {
      _ = flush(held.descriptor)
    }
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

  /// Removes the transcript `name` in the open directory `directory`, still the file `info` describes, unless a
  /// writer holds it or it was written to since `cutoff`. The lock a writer would take is held while it goes, so
  /// none can take the file up meanwhile.
  func removeUnlessHeld(
    _ name: String, in directory: Int32, identifiedBy info: stat, expiredBefore cutoff: Date
  ) -> Bool {
    let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { return false }
    defer { unlockAndClose(descriptor) }
    var opened = stat()
    guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
      flock(descriptor, LOCK_EX | LOCK_NB) == 0
    else { return false }
    // Read again under the lock: a writer may have added a line, and let go, since `info` was read.
    var locked = stat()
    guard fstat(descriptor, &locked) == 0, TranscriptStore.isExpired(locked, before: cutoff) else {
      return false
    }
    return unlinkat(directory, name, 0) == 0
  }

  private func check(_ info: stat, _ subject: String, kind: mode_t, mode: mode_t) throws(Refusal) {
    if let refusal = TranscriptStore.refusal(of: info, subject, kind: kind, mode: mode, userID: userID) {
      throw Refusal(refusal)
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
    /// The operator's messages that nothing answered, this many of the last, were withdrawn.
    case withdrawn(Int)
  }

  /// Unix seconds.
  var time: Int64
  var event: Event

  private enum CodingKeys: String, CodingKey {
    case kind, time, message, id, name, input, decision, route, title, count
  }

  /// The members each kind of line has, and no other.
  private static let members: [String: Set<CodingKeys>] = {
    let message: Set<CodingKeys> = [.kind, .time, .message]
    return [
      "operator": message, "assistant": message, "tool_result": message,
      "tool_call": [.kind, .time, .id, .name, .input], "approval": [.kind, .time, .decision, .id, .name],
      "route": [.kind, .time, .route], "title": [.kind, .time, .title], "withdrawn": [.kind, .time, .count],
    ]
  }()

  /// The members a message has, as HistoryCoding writes it, and those of each kind of its parts.
  private static let messageMembers: Set = ["v", "role", "parts", "providerContent"]
  private static let partMembers: [String: Set<String>] = [
    "text": ["kind", "text"], "tool_call": ["kind", "id", "name", "input"],
    "tool_result": ["kind", "id", "content", "isError"],
  ]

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
    // A member no writer writes is refused, as in the settings file, so that nothing on disk goes unread.
    guard case .object(let line) = try decoder.singleValueContainer().decode(JSONValue.self),
      let allowed = Self.members[kind]?.map(\.rawValue), Set(line.keys).isSubset(of: allowed),
      line["message"].map(Self.hasOnlyKnownMembers) ?? true
    else { throw corrupted(.kind) }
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
    case "withdrawn": event = .withdrawn(try container.decode(Int.self, forKey: .count))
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
    case .withdrawn(let count):
      try container.encode("withdrawn", forKey: .kind)
      try container.encode(count, forKey: .count)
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

  /// The line `line` spells; nil when it is not one. A line naming a member twice is not: the decoder would keep
  /// one of the two. The scan refuses nesting at the depth the decoder does, as each counts one level per array or
  /// object from the line itself, so what one takes the other takes too.
  static func decoded(_ line: Data) -> TranscriptLine? {
    guard (try? DuplicateKeyScan.check(line)) != nil else { return nil }
    return try? JSONDecoder().decode(TranscriptLine.self, from: line)
  }

  /// Whether `message`, and each of its parts, has only the members HistoryCoding writes; what it holds is checked
  /// as it is decoded.
  private static func hasOnlyKnownMembers(_ message: JSONValue) -> Bool {
    guard case .object(let members) = message, Set(members.keys).isSubset(of: messageMembers) else {
      return false
    }
    guard case .array(let parts) = members["parts"] else { return true }
    return parts.allSatisfy { part in
      guard case .object(let members) = part, case .string(let kind) = members["kind"],
        let allowed = partMembers[kind]
      else { return true }
      return Set(members.keys).isSubset(of: allowed)
    }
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

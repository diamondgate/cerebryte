import Foundation
import Logging

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// One line about a tool call that changed state or was refused or declined. It holds nothing the model said;
/// the tool's name, the arguments and the job id are the model's or a result's, so untrusted.
public struct AuditEntry: Codable, Equatable, Sendable {
  /// Unix seconds.
  public var time: Int64
  public var conversation: String
  public var tool: String
  public var arguments: JSONValue
  public var decision: String
  /// `prompt`, `builtin`, `file` or `session`.
  public var decisionSource: String
  public var jobID: String?
  /// `started` for a change about to be run, and what became of the call on the line after.
  public var outcome: String

  public init(
    time: Int64, conversation: String, tool: String, arguments: JSONValue, decision: String,
    decisionSource: String, jobID: String?, outcome: String
  ) {
    self.time = time
    self.conversation = conversation
    self.tool = tool
    self.arguments = arguments
    self.decision = decision
    self.decisionSource = decisionSource
    self.jobID = jobID
    self.outcome = outcome
  }
}

/// Why a file cannot be the journal.
public enum AuditJournalError: String, Error, Equatable {
  case notRegular = "not a regular file"
  case wrongPermissions = "not owned by this user with mode 0600"
  case linked = "has another name (a hard link)"
  case cannotOpen = "cannot be opened"
  case cannotWrite = "cannot be written"
}

/// An append-only file of JSON lines, one per entry, that only its owner can read or write.
public final class AuditJournal: Sendable {
  /// Writes a line to the file, flushes the file to disk and closes it. Tests stand in for them to fail part
  /// way.
  typealias Write = @Sendable (FileHandle, Data) throws -> Void
  typealias Sync = @Sendable (Int32) -> Bool
  package typealias Close = @Sendable (FileHandle) throws -> Void
  package static let closeFile: Close = { try $0.close() }

  /// How long to wait for another writer's lock: a change must not hang on one that is never released.
  private let lockWait: Duration

  private let path: String
  private let write: Write
  private let sync: Sync
  private let close: Close
  private let logger: Logger
  /// Opening, locking, writing and syncing block, so they run here and never on a thread of Swift's shared pool:
  /// a slow sync there would stop every other task in the process. Being serial, it writes one line at a time.
  private let writing = DispatchQueue(label: "cerebryte.agent.audit-journal")

  /// Creates the file at `path` if there is none. Refuses anything there but a regular file of this user's with
  /// mode 0600 and no other name, and a symbolic link.
  public convenience init(path: String) throws(AuditJournalError) {
    try self.init(path: path, sync: { AuditJournal.flush($0) })
  }

  /// As `init(path:)`, with the warning of a file that could not be closed going to `logger`. Tests stand in for
  /// `close` to fail it.
  package convenience init(
    path: String, logger: Logger, close: @escaping Close = AuditJournal.closeFile
  ) throws(AuditJournalError) {
    try self.init(path: path, sync: { AuditJournal.flush($0) }, close: close, logger: logger)
  }

  init(
    path: String, sync: @escaping Sync,
    write: @escaping Write = { file, line in try file.write(contentsOf: line) },
    close: @escaping Close = AuditJournal.closeFile, logger: Logger = Logger(label: "cerebryte.agent"),
    lockWait: Duration = .seconds(2)
  ) throws(AuditJournalError) {
    self.path = path
    self.lockWait = lockWait
    self.write = write
    self.sync = sync
    self.close = close
    self.logger = logger
    _ = try Self.openChecked(path)
  }

  /// Appends `entry` as one line and flushes it to disk, or throws and leaves no part of it. The file is opened
  /// and checked anew, so that one moved away or opened up to others since gets nothing. Returns only once the
  /// line is on disk or refused, even if the calling task is canceled meanwhile.
  public func record(_ entry: AuditEntry) async throws(AuditJournalError) {
    let written = await withCheckedContinuation {
      (continuation: CheckedContinuation<AuditJournalError?, Never>) in
      writing.async {
        do throws(AuditJournalError) {
          try self.writeNow(entry)
          continuation.resume(returning: nil)
        } catch {
          continuation.resume(returning: error)
        }
      }
    }
    if let written { throw written }
  }

  private func writeNow(_ entry: AuditEntry) throws(AuditJournalError) {
    let file = try Self.openChecked(path)
    defer { try? file.close() }
    do {
      try append(Self.line(entry), to: file)
    } catch {
      throw .cannotWrite
    }
    // The line is flushed by now, so it is recorded whatever closing says.
    do {
      try close(file)
    } catch {
      logger.warning("tui_audit_close_failed")
    }
  }

  private func append(_ line: Data, to file: FileHandle) throws {
    let descriptor = file.fileDescriptor
    // Held until this returns, so that cutting a failed line off cannot cut off another process's.
    try Self.lock(descriptor, waiting: lockWait)
    // Given up before the file is closed: closing alone would leave the lock held while a child being started
    // still has its copy of the descriptor, which it does until it execs.
    defer { flock(descriptor, LOCK_UN) }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw AuditJournalError.cannotWrite }
    var line = line
    // A line cut short, as by a process that died writing it, is ended so that this one stands alone.
    if info.st_size > 0 {
      var last: UInt8 = 0
      guard pread(descriptor, &last, 1, info.st_size - 1) == 1 else { throw AuditJournalError.cannotWrite }
      if last != UInt8(ascii: "\n") { line = Data("\n".utf8) + line }
    }
    do {
      try write(file, line)
      guard sync(descriptor) else { throw AuditJournalError.cannotWrite }
    } catch {
      _ = ftruncate(descriptor, info.st_size)
      throw error
    }
  }

  private static func lock(_ descriptor: Int32, waiting lockWait: Duration) throws(AuditJournalError) {
    let deadline = ContinuousClock.now + lockWait
    while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < deadline else { throw .cannotWrite }
      usleep(20_000)
    }
  }

  /// Flushes the file open as `descriptor` to the disk itself, as far as its filesystem can.
  package static func flush(_ descriptor: Int32) -> Bool {
    #if canImport(Darwin)
      // On Darwin fsync leaves the data in the drive's cache; not every filesystem can do more.
      if fcntl(descriptor, F_FULLFSYNC) == 0 { return true }
      guard errno == ENOTSUP || errno == EINVAL else { return false }
    #endif
    return fsync(descriptor) == 0
  }

  /// `entry` as a line of JSON that a terminal can show.
  private static func line(_ entry: AuditEntry) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return Data((String(decoding: try encoder.encode(entry), as: UTF8.self).terminalSafeJSON + "\n").utf8)
  }

  private static func openChecked(_ path: String) throws(AuditJournalError) -> FileHandle {
    // O_RDWR: the last byte is read before a line is appended. O_NONBLOCK: a pipe must not be waited for.
    let flags = O_RDWR | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    var descriptor = open(path, flags | O_CREAT | O_EXCL, mode_t(0o600))
    let created = descriptor >= 0
    if !created && errno == EEXIST { descriptor = open(path, flags) }
    guard descriptor >= 0 else { throw errno == ELOOP ? .notRegular : .cannotOpen }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    // The umask can only clear bits; fchmod makes a new journal's mode exactly 0600 whatever it is.
    if created && fchmod(descriptor, 0o600) != 0 { throw .cannotOpen }
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .cannotOpen }
    guard info.st_mode & S_IFMT == S_IFREG else { throw .notRegular }
    guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { throw .wrongPermissions }
    guard info.st_nlink == 1 else { throw .linked }
    return file
  }
}

extension String {
  /// This JSON text with every character that could drive or reorder a terminal showing it written as an escape.
  /// The encoder escapes C0 controls; the rest are escaped here. Only a string can hold such a character, so the
  /// JSON means the same.
  package var terminalSafeJSON: String {
    var escaped = ""
    for scalar in unicodeScalars {
      switch scalar.value {
      case 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069:
        let digits = String(scalar.value, radix: 16)
        escaped += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
      default: escaped.unicodeScalars.append(scalar)
      }
    }
    return escaped
  }
}

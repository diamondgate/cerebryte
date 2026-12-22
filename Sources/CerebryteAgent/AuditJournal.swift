import Foundation
import Synchronization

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
  case cannotOpen = "cannot be opened"
  case cannotWrite = "cannot be written"
}

/// An append-only file of JSON lines, one per entry, that only its owner can read or write.
public final class AuditJournal: Sendable {
  /// Writes a line to the file, and flushes the file to disk. Tests stand in for them to fail part way.
  typealias Write = @Sendable (FileHandle, Data) throws -> Void
  typealias Sync = @Sendable (Int32) -> Bool

  private let path: String
  private let write: Write
  private let sync: Sync
  private let writing = Mutex(())

  /// Creates the file at `path` if there is none. Refuses anything there but a regular file of this user's with
  /// mode 0600, and a symbolic link.
  public convenience init(path: String) throws(AuditJournalError) {
    try self.init(path: path, sync: { fsync($0) == 0 })
  }

  init(
    path: String, sync: @escaping Sync,
    write: @escaping Write = { file, line in try file.write(contentsOf: line) }
  ) throws(AuditJournalError) {
    self.path = path
    self.write = write
    self.sync = sync
    _ = try Self.openChecked(path)
  }

  /// Appends `entry` as one line and flushes it to disk, or throws and leaves no part of it. The file is opened
  /// and checked anew, so that one moved away or opened up to others since gets nothing.
  public func record(_ entry: AuditEntry) throws(AuditJournalError) {
    try writing.withLock { _ throws(AuditJournalError) in
      let file = try Self.openChecked(path)
      defer { try? file.close() }
      do {
        try append(Self.line(entry), to: file)
        try file.close()
      } catch {
        throw .cannotWrite
      }
    }
  }

  private func append(_ line: Data, to file: FileHandle) throws {
    let descriptor = file.fileDescriptor
    // Held until the file is closed, so that cutting a failed line off cannot cut off another process's.
    guard flock(descriptor, LOCK_EX) == 0 else { throw AuditJournalError.cannotWrite }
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

  /// `entry` as a line of JSON. The encoder escapes C0 controls; what else could drive or reorder a terminal
  /// that shows the file is escaped here. Only a string can hold such a character, so the JSON means the same.
  private static func line(_ entry: AuditEntry) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let json = String(decoding: try encoder.encode(entry), as: UTF8.self)
    var line = ""
    for scalar in json.unicodeScalars {
      switch scalar.value {
      case 0x7F...0x9F, 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069:
        let digits = String(scalar.value, radix: 16)
        line += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
      default: line.unicodeScalars.append(scalar)
      }
    }
    return Data((line + "\n").utf8)
  }

  private static func openChecked(_ path: String) throws(AuditJournalError) -> FileHandle {
    // O_RDWR: the last byte is read before a line is appended. O_NONBLOCK: a pipe must not be waited for.
    let flags = O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    let descriptor = open(path, flags, mode_t(0o600))
    guard descriptor >= 0 else { throw errno == ELOOP ? .notRegular : .cannotOpen }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw .cannotOpen }
    guard info.st_mode & S_IFMT == S_IFREG else { throw .notRegular }
    guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600 else { throw .wrongPermissions }
    return file
  }
}

import Foundation
import Logging
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// One tool call that changed state or was refused or declined. It holds nothing the model said; the tool's
/// name, the arguments and the job id are the model's or a result's, so untrusted.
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
  private let path: String
  private let logger = Logger(label: "cerebryte.agent")
  private let writing = Mutex(())

  /// Creates the file at `path` if there is none. Refuses anything there but a regular file of this user's with
  /// mode 0600, and a symbolic link.
  public init(path: String) throws(AuditJournalError) {
    self.path = path
    _ = try Self.openChecked(path)
  }

  /// Appends `entry` as one line. The file is opened and checked anew, so that one moved away or opened up to
  /// others since gets nothing. A failure is logged, since the call it records has already happened.
  public func record(_ entry: AuditEntry) {
    do {
      try writing.withLock { _ throws(AuditJournalError) in try append(entry) }
    } catch {
      logger.error("audit_write_failed", metadata: ["reason": "\(error.rawValue)"])
    }
  }

  private func append(_ entry: AuditEntry) throws(AuditJournalError) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let file = try Self.openChecked(path)
    defer { try? file.close() }
    do {
      try file.write(contentsOf: try encoder.encode(entry) + Data("\n".utf8))
    } catch {
      throw .cannotWrite
    }
  }

  private static func openChecked(_ path: String) throws(AuditJournalError) -> FileHandle {
    // O_NONBLOCK: opening a pipe that nothing reads from would otherwise wait for a reader.
    let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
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

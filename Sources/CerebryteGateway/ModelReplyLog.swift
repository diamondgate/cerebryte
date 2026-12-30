import Foundation
import Synchronization

/// How a model request ended (docs/spec/gateway.md, "The reply"): an open set, so a reader takes a value it does not
/// know as an end all the same.
public struct ModelRequestEnd: RawRepresentable, Hashable, Sendable {
  public let rawValue: String

  public init(rawValue: String) { self.rawValue = rawValue }

  /// The provider's reply came to its end, whatever its status.
  public static let completed = ModelRequestEnd(rawValue: "completed")
  /// The request was stopped before its reply ended.
  public static let canceled = ModelRequestEnd(rawValue: "canceled")
  /// No reply came: the provider could not be reached, or its connection failed before a status.
  public static let upstreamUnreachable = ModelRequestEnd(rawValue: "upstream_unreachable")
  /// The provider's connection failed after its status, partway through the reply.
  public static let upstreamCut = ModelRequestEnd(rawValue: "upstream_cut")
  /// The provider refused the gateway's credential; nothing of its answer is kept.
  public static let credentialRefused = ModelRequestEnd(rawValue: "credential_refused")
  /// The reply grew past the most the gateway keeps, and the gateway cut it.
  public static let replyTooLarge = ModelRequestEnd(rawValue: "reply_too_large")
  /// The gateway stopped.
  public static let shutdown = ModelRequestEnd(rawValue: "shutdown")
}

/// The provider's status and the few of its headers a client is given, once they are known.
public struct UpstreamHead: Equatable, Sendable {
  public let status: Int
  /// Only the headers named in ``kept``, by their lowercase names, each one the provider sent.
  public let headers: [String: String]

  /// The headers kept: every other header the provider sends is dropped.
  public static let kept = ["content-type", "retry-after", "x-should-retry", "request-id"]

  /// `status`, and of `headers`, whatever the case of their names, only those ``kept``.
  public init(status: Int, headers: [String: String]) {
    self.status = status
    var keptHeaders: [String: String] = [:]
    for (name, value) in headers where Self.kept.contains(name.lowercased()) {
      keptHeaders[name.lowercased()] = value
    }
    self.headers = keptHeaders
  }
}

/// What the gateway holds of a model request's reply: its bytes as received, never parsed, the provider's head
/// once known, and its end once ended.
public struct ModelReply: Equatable, Sendable {
  public internal(set) var bytes = Data()
  public internal(set) var upstream: UpstreamHead?
  public internal(set) var end: ModelRequestEnd?

  /// At most `count` bytes from `offset`, with the head once known, and the end once ended and every byte read;
  /// nil for an offset past the bytes held, or a negative one.
  public func read(from offset: Int, atMost count: Int) -> ModelReplyRead? {
    guard (0...bytes.count).contains(offset), count >= 0 else { return nil }
    let upTo = offset + min(count, bytes.count - offset)
    let read = bytes.subdata(in: (bytes.startIndex + offset)..<(bytes.startIndex + upTo))
    return ModelReplyRead(
      offset: offset, bytes: read, upstream: upstream, end: upTo == bytes.count ? end : nil)
  }
}

/// One read of a ``ModelReply``.
public struct ModelReplyRead: Equatable, Sendable {
  public let offset: Int
  public let bytes: Data
  public let upstream: UpstreamHead?
  /// The end, given only with the last byte read.
  public let end: ModelRequestEnd?
}

/// A model request's reply as it arrives, held in memory only: bytes appended as received up to ``maximumBytes``,
/// the head recorded once, and the first end kept.
public final class ModelReplyLog: Sendable {
  /// The most bytes it holds: the gateway's `model_reply_max_bytes`.
  public let maximumBytes: Int
  private let reply = Mutex(ModelReply())

  public init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

  /// What it holds now.
  public var snapshot: ModelReply { reply.withLock { $0 } }

  /// ``ModelReply/read(from:atMost:)`` of what it holds now.
  public func read(from offset: Int, atMost count: Int) -> ModelReplyRead? {
    snapshot.read(from: offset, atMost: count)
  }

  /// Records the provider's head, unless one is recorded already or the reply ended.
  func record(_ head: UpstreamHead) {
    reply.withLock { reply in
      guard reply.upstream == nil, reply.end == nil else { return }
      reply.upstream = head
    }
  }

  /// Appends `chunk`; false once the reply ended, which a chunk that would take it past ``maximumBytes`` does,
  /// as `reply_too_large`, keeping nothing of that chunk. The caller then stops reading the provider.
  func append(_ chunk: Data) -> Bool {
    reply.withLock { reply in
      guard reply.end == nil else { return false }
      guard chunk.count <= maximumBytes - reply.bytes.count else {
        reply.end = .replyTooLarge
        return false
      }
      reply.bytes.append(chunk)
      return true
    }
  }

  /// Ends the reply with `end`, unless it ended already: the first end stands.
  func end(_ end: ModelRequestEnd) {
    reply.withLock { reply in
      if reply.end == nil { reply.end = end }
    }
  }
}

/// The replies the gateway holds, one log for each model request, by the peer that sent it and the request's id, each
/// holding at most ``maximumBytes``. How many logs it holds at once is bounded by the operation that starts a
/// request, which opens them, and not here.
public final class ModelReplyLogs: Sendable {
  public struct Key: Hashable, Sendable {
    public let peer: String
    public let requestID: String

    public init(peer: String, requestID: String) {
      self.peer = peer
      self.requestID = requestID
    }
  }

  public let maximumBytes: Int
  private let logs = Mutex<[Key: ModelReplyLog]>([:])

  /// Logs that each hold at most `maximumBytes`: the setting `model_reply_max_bytes`.
  public init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

  /// A new, empty log for `key`; nil when there is one for it already, which is left as it is.
  func open(_ key: Key) -> ModelReplyLog? {
    logs.withLock { logs in
      guard logs[key] == nil else { return nil }
      let log = ModelReplyLog(maximumBytes: maximumBytes)
      logs[key] = log
      return log
    }
  }

  func log(for key: Key) -> ModelReplyLog? { logs.withLock { $0[key] } }

  /// Lets the log for `key` go: what it held is gone.
  func remove(_ key: Key) { logs.withLock { _ = $0.removeValue(forKey: key) } }
}

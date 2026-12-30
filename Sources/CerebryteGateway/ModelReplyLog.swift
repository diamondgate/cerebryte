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
  /// No one read the reply for too long, and the gateway stopped it.
  public static let abandoned = ModelRequestEnd(rawValue: "abandoned")
  /// No reply came: the provider could not be reached, or its connection failed before a status.
  public static let upstreamUnreachable = ModelRequestEnd(rawValue: "upstream_unreachable")
  /// The provider's connection failed after its status, partway through the reply.
  public static let upstreamCut = ModelRequestEnd(rawValue: "upstream_cut")
  /// The provider refused the gateway's credential; nothing of its answer is kept.
  public static let credentialRefused = ModelRequestEnd(rawValue: "credential_refused")
  /// The reply grew past the most the gateway keeps, and the gateway cut it.
  public static let replyTooLarge = ModelRequestEnd(rawValue: "reply_too_large")
  /// A roster the gateway adopted ended the peer's grant for the route.
  public static let grantEnded = ModelRequestEnd(rawValue: "grant_ended")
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
/// once known, and its end once ended; once it is let go, only its end and its length.
public struct ModelReply: Equatable, Sendable {
  public internal(set) var bytes = Data()
  public internal(set) var upstream: UpstreamHead?
  public internal(set) var end: ModelRequestEnd?
  /// Once the gateway let go of its bytes and head, how many bytes it held; nil while it holds them.
  public internal(set) var letGo: Int?

  /// The reply's total byte count: of the bytes held, or held before they were let go.
  public var length: Int { letGo ?? bytes.count }

  /// At most `count` bytes from `offset`, with the head once known, and the end and the length once ended and every
  /// byte read; nil for an offset past the bytes held, or a negative one. Once let go, the end and the length alone,
  /// at any offset.
  public func read(from offset: Int, atMost count: Int) -> ModelReplyRead? {
    guard offset >= 0, count >= 0 else { return nil }
    if let letGo {
      return ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: end, length: letGo)
    }
    guard offset <= bytes.count else { return nil }
    let upTo = offset + min(count, bytes.count - offset)
    let read = bytes.subdata(in: (bytes.startIndex + offset)..<(bytes.startIndex + upTo))
    let last = upTo == bytes.count && end != nil
    return ModelReplyRead(
      offset: offset, bytes: read, upstream: upstream, end: last ? end : nil, length: last ? bytes.count : nil
    )
  }
}

/// One read of a ``ModelReply``.
public struct ModelReplyRead: Equatable, Sendable {
  public let offset: Int
  public let bytes: Data
  public let upstream: UpstreamHead?
  /// The end, given only with the last byte read.
  public let end: ModelRequestEnd?
  /// With the end, the reply's total byte count; nil without it, or when it is not known.
  public let length: Int?
}

/// A model request's reply as it arrives, held in memory only: bytes appended as received up to ``maximumBytes``,
/// the head recorded once, and the first end kept, with the settlement it fixes (``Settlement``).
public final class ModelReplyLog: Sendable {
  /// The most bytes it holds: the gateway's `model_reply_max_bytes`.
  public let maximumBytes: Int
  private let state = Mutex(State())
  private let recordingAsked = Atomic(false)

  private struct State {
    var reply = ModelReply()
    /// Whether the request was handed to the transport, so may have reached the provider.
    var dispatched = false
    /// What a reply that came to its end reported it used, priced.
    var charge: UsageCharge?
    /// Fixed with the end.
    var settlement: Settlement?

    /// Ends the reply with `end`, unless it ended already, and fixes its settlement.
    mutating func finish(_ end: ModelRequestEnd) {
      guard reply.end == nil else { return }
      reply.end = end
      settlement = Settlement(
        end: end, status: reply.upstream?.status, dispatched: dispatched, charge: charge)
    }
  }

  public init(maximumBytes: Int) { self.maximumBytes = maximumBytes }

  /// Whether recording its end was asked before: false the first time only, whoever asks, the provider's task or
  /// what ended it, and whether or not the gateway still holds the request.
  func askToRecord() -> Bool {
    !recordingAsked.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged
  }

  /// What it holds now.
  public var snapshot: ModelReply { state.withLock { $0.reply } }

  /// Its end, once it ended.
  public var end: ModelRequestEnd? { state.withLock { $0.reply.end } }

  /// Once it ended, its end, the reply's total byte count, the provider's status, and the settlement, all read at
  /// once; nil while it runs.
  var ending: (end: ModelRequestEnd, length: Int, status: Int?, settlement: Settlement)? {
    state.withLock { state in
      guard let end = state.reply.end, let settlement = state.settlement else { return nil }
      return (end, state.reply.length, state.reply.upstream?.status, settlement)
    }
  }

  /// ``ModelReply/read(from:atMost:)`` of what it holds now: sliced under the lock, so no copy of the whole reply is
  /// held for an append to copy again.
  public func read(from offset: Int, atMost count: Int) -> ModelReplyRead? {
    state.withLock { $0.reply.read(from: offset, atMost: count) }
  }

  /// Marks the request handed to the transport, from when it may reach the provider; false once the reply ended,
  /// and then it is not sent.
  func dispatch() -> Bool {
    state.withLock { state in
      guard state.reply.end == nil else { return false }
      state.dispatched = true
      return true
    }
  }

  /// Records the provider's head, unless one is recorded already or the reply ended.
  func record(_ head: UpstreamHead) {
    state.withLock { state in
      guard state.reply.upstream == nil, state.reply.end == nil else { return }
      state.reply.upstream = head
    }
  }

  /// Appends `chunk`; false once the reply ended, which a chunk that would take it past ``maximumBytes`` does,
  /// as `reply_too_large`, keeping nothing of that chunk. The caller then stops reading the provider.
  func append(_ chunk: Data) -> Bool {
    state.withLock { state in
      guard state.reply.end == nil else { return false }
      guard chunk.count <= maximumBytes - state.reply.bytes.count else {
        state.finish(.replyTooLarge)
        return false
      }
      state.reply.bytes.append(chunk)
      return true
    }
  }

  /// Ends the reply with `end`, unless it ended already: the first end stands.
  func end(_ end: ModelRequestEnd) {
    state.withLock { $0.finish(end) }
  }

  /// Ends the reply `completed`, unless it ended already, with what its usage costs: nil when none was read.
  func complete(charging charge: UsageCharge?) {
    state.withLock { state in
      guard state.reply.end == nil else { return }
      state.charge = charge
      state.finish(.completed)
    }
  }

  /// Ends the reply with `end`, unless it ended already, as a request the transport sent no byte of: never sent.
  func endUnsent(_ end: ModelRequestEnd) {
    state.withLock { state in
      guard state.reply.end == nil else { return }
      state.dispatched = false
      state.finish(end)
    }
  }

  /// Lets go of the bytes and the head of a reply that ended, keeping its end, its length and its settlement, so a
  /// read still in flight gives the end and length alone; a reply not yet ended is left as it is.
  func letGo() {
    state.withLock { state in
      guard state.reply.end != nil, state.reply.letGo == nil else { return }
      state.reply.letGo = state.reply.bytes.count
      state.reply.bytes = Data()
      state.reply.upstream = nil
    }
  }
}

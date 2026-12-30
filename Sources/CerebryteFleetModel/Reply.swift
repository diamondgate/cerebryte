import CerebryteAgent
import CerebryteGatewayAPI
import Foundation
import Synchronization

/// A started request's reply, read from the gateway through a session of its own, from offset 0 until its end, and
/// handed on as the provider's status, headers and lines (docs/spec/gateway.md, "Reading").
///
/// It is read to its end whether or not its lines are, since a request holds a place against the gateway's capacity
/// until a read gives its end. It is canceled at the gateway when the task that waits for its head or its lines is
/// canceled, or when its reading stops before the end, so that it stops costing and frees its place, but once only,
/// and never once its end was read: canceling a request that runs on counts it at its reservation.
final class Reply: Sendable {
  /// How long a read waits for bytes. With the whole backoff after it, it stays under the 30 s in which the gateway
  /// abandons a running request no read began for (`model_reply_abandon_seconds`).
  static let wait: Int64 = 15
  /// The waits before each time in a row a read is sent again, about 7 s in all, after its session failed, or after
  /// an answer that says the gateway may answer it soon, so that a coordinator's restart or a link back in a few
  /// seconds does not end the reply: after the last, the reply is given up.
  static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]

  private enum Phase {
    case reading
    case ended
    case canceled
  }

  private let id: String
  private let session: GatewaySession
  private let control: GatewaySession
  private let clock: any Clock<Duration>
  private let lines = ReplyLines()
  private let phase = Mutex(Phase.reading)
  private let reader = Mutex<Task<Void, Never>?>(nil)

  init(id: String, reading session: GatewaySession, control: GatewaySession, clock: any Clock<Duration>) {
    self.id = id
    self.session = session
    self.control = control
    self.clock = clock
  }

  /// Starts reading and waits for the provider's status and headers. Throws what ended the reply before they came.
  func response() async throws -> HTTPStreamResponse {
    reader.withLock { $0 = Task { await self.read() } }
    let head: Components.Schemas.UpstreamHead
    do {
      head = try await withTaskCancellationHandler {
        try await lines.head()
      } onCancel: {
        self.cancel()
      }
    } catch ProviderError.unreachable {
      // The request was started, so the provider must not start it again as a new one.
      throw FinalProviderError(.unreachable)
    }
    let release = LinesRelease(self)
    let stream = AsyncThrowingStream<String, any Error> { [lines] in
      try await withTaskCancellationHandler {
        try await lines.next()
      } onCancel: {
        release.reply.cancel()
      }
    }
    return HTTPStreamResponse(
      status: Int(head.status), headers: Self.kept(head.headers.additionalProperties), lines: stream)
  }

  /// The provider's headers that are handed on, lowercased; no other is.
  static let keptHeaders: Set = ["content-type", "retry-after", "x-should-retry", "request-id"]

  /// The kept headers of a head. Of names that differ only in case, the one that sorts first is kept, whatever the
  /// order the head held them in.
  private static func kept(_ headers: [String: String]) -> [String: String] {
    var kept: [String: String] = [:]
    for name in headers.keys.sorted() {
      let lowered = name.lowercased()
      guard keptHeaders.contains(lowered), kept[lowered] == nil, let value = headers[name] else { continue }
      kept[lowered] = value
    }
    return kept
  }

  /// Its lines were let go of: none read from now on is kept.
  fileprivate func letGo() {
    let lines = lines
    Task { await lines.letGo() }
  }

  /// Stops reading, ends the reply's lines as canceled and cancels the request at the gateway, unless it ended.
  fileprivate func cancel() {
    guard stop(as: .canceled) else { return }
    reader.withLock { $0?.cancel() }
    let lines = lines
    Task { await lines.fail(CancellationError()) }
    sendCancel()
  }

  /// Ends the reading phase as `phase`; false when it had already ended.
  private func stop(as next: Phase) -> Bool {
    phase.withLock { phase in
      guard case .reading = phase else { return false }
      phase = next
      return true
    }
  }

  /// Best effort: a cancel that fails leaves the request to end on its own.
  private func sendCancel() {
    let control = control
    let id = id
    Task {
      _ = try? await control.exchange { client in
        try await client.cancelModelRequest(path: .init(request_id: id))
      }
    }
  }

  private func read() async {
    var offset: Int64 = 0
    var splitter = LineSplitter()
    var failures = 0
    var hasHead = false
    while !Task.isCancelled {
      let answer: Operations.readModelStream.Output
      do {
        let query = Operations.readModelStream.Input.Query(offset: offset, wait: Self.wait)
        answer = try await session.exchange { [id] client in
          try await client.readModelStream(path: .init(request_id: id), query: query)
        }
      } catch {
        guard !Task.isCancelled, await backOff(after: &failures) else { return }
        continue
      }
      let stream: Components.Schemas.ModelStream
      switch answer {
      case .ok(let ok):
        switch ok.body {
        case .json(let json): stream = json
        }
        failures = 0
      case .default(let status, let problem) where Self.passes(status: status, problem):
        guard await backOff(after: &failures) else { return }
        continue
      case .default(let status, let problem):
        let error = (try? Refusal(status: status, problem).error) ?? ProviderError.unreachable
        return await give(up: error)
      }
      guard stream.offset == offset else { return await give(up: ProviderError.streamEnded) }
      if !hasHead, let upstream = stream.upstream {
        hasHead = true
        await lines.give(head: upstream)
      }
      var taken: [String] = []
      do {
        for byte in stream.bytes.data {
          if let line = try splitter.take(byte) { taken.append(line) }
        }
      } catch {
        return await give(up: error)
      }
      offset += Int64(stream.bytes.data.count)
      await lines.append(taken)
      guard let end = stream.end else { continue }
      return await finish(at: end, offset: offset, splitter: &splitter, hasHead: hasHead)
    }
  }

  /// Whether a read's refusal may pass if the read is sent again: the session's own request budget, 429
  /// `rate_limited`, and a 503, such as `session_unavailable`, `roster_stale` or a clock's. Any other is final.
  private static func passes(status: Int, _ problem: Components.Responses.Problem) -> Bool {
    status == 503 || (status == 429 && (try? problem.body.json.reason) == "rate_limited")
  }

  /// Waits the next of the backoff's waits and is true; past the last, it gives the reply up as unreachable and is
  /// false. A cancel cancels this task, which ends the wait at once; the wait holds no session.
  private func backOff(after failures: inout Int) async -> Bool {
    guard failures < Self.backoff.count else {
      await give(up: ProviderError.unreachable)
      return false
    }
    do {
      try await clock.sleep(for: Self.backoff[failures])
    } catch {
      await give(up: error)
      return false
    }
    failures += 1
    return true
  }

  /// The reply's end was read: the whole reply when `length` is the bytes read, and cut otherwise.
  private func finish(
    at end: Components.Schemas.ModelRequestEnd, offset: Int64, splitter: inout LineSplitter, hasHead: Bool
  ) async {
    guard stop(as: .ended) else { return }
    guard hasHead else {
      // A credential the provider refused is the gateway's to replace; every other end before the provider
      // answered is one a new start may not meet.
      let refused = end.state == "credential_refused"
      return await lines.fail(refused ? FinalProviderError(.unauthorized) : ProviderError.unreachable)
    }
    guard end.length == offset else { return await lines.fail(ProviderError.streamEnded) }
    do {
      if let line = try splitter.finish() { await lines.append([line]) }
      await lines.finish()
    } catch {
      await lines.fail(error)
    }
  }

  /// Reading stopped before the end: the lines end with `error`, and the request is canceled.
  private func give(up error: any Error) async {
    guard stop(as: .canceled) else { return }
    await lines.fail(error)
    sendCancel()
  }
}

/// Tells its reply that its lines were let go of, and cancels it when they were let go of in a task that was
/// canceled. A stream that was asked for its next line in a task already canceled lets go of what makes its lines
/// without asking it for one, so the handler that cancels the reply in a task canceled while it waits for a line
/// never runs. Lines let go of in a task that was not canceled, once the provider's message ended, leave the reply
/// to be read to its end, keeping none of it.
private final class LinesRelease: Sendable {
  let reply: Reply

  init(_ reply: Reply) { self.reply = reply }

  deinit {
    if Task.isCancelled { reply.cancel() }
    reply.letGo()
  }
}

/// A reply's head and lines, as they are read, until it ends or fails, for the one task that waits for each.
actor ReplyLines {
  /// The most bytes of lines kept for a reader that has not taken them. Past it, the lines end, and the reply is
  /// read on to its end, keeping none of it, so that its place at the gateway is freed.
  static let maxPendingBytes = 1 << 20

  private enum State {
    case open
    case finished
    case failed(any Error)
  }

  private var state = State.open
  private var upstream: Components.Schemas.UpstreamHead?
  private var pending: [String] = []
  private var taken = 0
  /// The bytes of the pending lines not yet taken, a line feed each.
  private var pendingBytes = 0
  private var isLetGo = false
  private var headWaiter: CheckedContinuation<Components.Schemas.UpstreamHead, any Error>?
  private var lineWaiter: CheckedContinuation<String?, any Error>?

  func give(head: Components.Schemas.UpstreamHead) {
    upstream = head
    headWaiter?.resume(returning: head)
    headWaiter = nil
  }

  func append(_ lines: [String]) {
    guard case .open = state, !isLetGo, !lines.isEmpty else { return }
    let bytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
    // At least one line is always kept, so that a line as long as a line may be is never refused.
    guard taken == pending.count || pendingBytes + bytes <= Self.maxPendingBytes else {
      return end(.failed(ProviderError.streamEnded))
    }
    pendingBytes += bytes
    pending += lines
    if let waiter = lineWaiter {
      lineWaiter = nil
      waiter.resume(returning: takeLine())
    }
  }

  func finish() { end(.finished) }

  func letGo() {
    isLetGo = true
    pending = []
    taken = 0
    pendingBytes = 0
  }

  func fail(_ error: any Error) { end(.failed(error)) }

  func head() async throws -> Components.Schemas.UpstreamHead {
    if let upstream { return upstream }
    if case .failed(let error) = state { throw error }
    return try await withCheckedThrowingContinuation { headWaiter = $0 }
  }

  func next() async throws -> String? {
    if taken < pending.count { return takeLine() }
    switch state {
    case .finished: return nil
    case .failed(let error): throw error
    case .open: return try await withCheckedThrowingContinuation { lineWaiter = $0 }
    }
  }

  private func end(_ ending: State) {
    guard case .open = state else { return }
    state = ending
    if let waiter = headWaiter, case .failed(let error) = ending {
      headWaiter = nil
      waiter.resume(throwing: error)
    }
    guard let waiter = lineWaiter else { return }
    lineWaiter = nil
    switch ending {
    case .failed(let error): waiter.resume(throwing: error)
    case .finished, .open: waiter.resume(returning: nil)
    }
  }

  private func takeLine() -> String? {
    guard taken < pending.count else { return nil }
    let line = pending[taken]
    taken += 1
    pendingBytes -= line.utf8.count + 1
    // Lines taken are let go of now and then, not each time, so taking one stays cheap.
    if taken >= 256, taken * 2 >= pending.count {
      pending.removeFirst(taken)
      taken = 0
    }
    return line
  }
}

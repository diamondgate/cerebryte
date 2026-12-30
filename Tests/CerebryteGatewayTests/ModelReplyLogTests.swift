import Foundation
import Testing

@testable import CerebryteGateway

// The reply log (docs/spec/gateway.md, "The reply"): bytes as received up to its most, the head once, the first end,
// and reads by offset.

@Test(.timeLimit(.minutes(1))) func aReplyHoldsItsBytesAsReceivedAndReadsThemByOffset() throws {
  let log = ModelReplyLog(maximumBytes: 1 << 20)
  #expect(
    log.read(from: 0, atMost: 10)
      == ModelReplyRead(offset: 0, bytes: Data(), upstream: nil, end: nil, length: nil))
  #expect(log.append(Data("event: a\n".utf8)))
  #expect(log.append(Data("data: {}\n\n".utf8)))
  let head = UpstreamHead(status: 200, headers: ["content-type": "text/event-stream"])
  log.record(head)
  #expect(log.snapshot.bytes == Data("event: a\ndata: {}\n\n".utf8))
  #expect(log.read(from: 0, atMost: 5)?.bytes == Data("event".utf8))
  #expect(log.read(from: 5, atMost: 1000)?.bytes == Data(": a\ndata: {}\n\n".utf8))
  #expect(
    log.read(from: 19, atMost: 5)
      == ModelReplyRead(offset: 19, bytes: Data(), upstream: head, end: nil, length: nil))
  #expect(log.read(from: 20, atMost: 5) == nil)
  #expect(log.read(from: -1, atMost: 5) == nil)
  #expect(log.read(from: 0, atMost: -1) == nil)
  // The end and the length come with the last byte read, never before.
  log.end(.completed)
  #expect(log.read(from: 0, atMost: 18)?.end == nil)
  #expect(log.read(from: 0, atMost: 18)?.length == nil)
  #expect(log.read(from: 0, atMost: 19)?.end == .completed)
  #expect(log.read(from: 0, atMost: 19)?.length == 19)
  #expect(log.read(from: 19, atMost: 0)?.end == .completed)
  #expect(log.read(from: 19, atMost: 0)?.length == 19)
  #expect(log.read(from: 3, atMost: 100)?.upstream == head)
}

/// A read is a function of what the log holds: the same read of the same reply answers the same.
@Test(.timeLimit(.minutes(1))) func aReadIsAFunctionOfTheReply() {
  var reply = ModelReply()
  reply.bytes = Data((0..<200).map { UInt8($0) })
  reply.upstream = UpstreamHead(status: 429, headers: ["retry-after": "5"])
  reply.end = .completed
  for offset in [0, 1, 99, 199, 200] {
    for count in [0, 1, 50, 300] {
      let read = reply.read(from: offset, atMost: count)
      #expect(read == reply.read(from: offset, atMost: count))
      let end = min(offset + count, 200)
      #expect(read?.bytes == Data((offset..<end).map { UInt8($0) }))
      #expect(read?.end == (end == 200 ? .completed : nil))
      #expect(read?.length == (end == 200 ? 200 : nil))
    }
  }
}

/// The log holds at most its most: a chunk that would take it past is not kept, and ends it `reply_too_large`.
@Test(.timeLimit(.minutes(1))) func aReplyPastItsMostEndsTooLarge() {
  let log = ModelReplyLog(maximumBytes: 10)
  #expect(log.append(Data(repeating: 1, count: 6)))
  #expect(log.append(Data(repeating: 2, count: 4)))
  #expect(log.snapshot.bytes.count == 10)
  #expect(!log.append(Data([3])))
  #expect(log.snapshot.end == .replyTooLarge)
  #expect(log.snapshot.bytes == Data(repeating: 1, count: 6) + Data(repeating: 2, count: 4))
  #expect(!log.append(Data()))

  let crossing = ModelReplyLog(maximumBytes: 10)
  #expect(crossing.append(Data(repeating: 1, count: 6)))
  #expect(!crossing.append(Data(repeating: 2, count: 5)))
  #expect(crossing.snapshot.bytes == Data(repeating: 1, count: 6))
  #expect(crossing.snapshot.end == .replyTooLarge)
}

/// The first end stands, and nothing is added or recorded once ended.
@Test(.timeLimit(.minutes(1))) func theFirstEndStands() {
  let log = ModelReplyLog(maximumBytes: 100)
  #expect(log.end == nil)
  log.end(.canceled)
  log.end(.completed)
  #expect(log.snapshot.end == .canceled)
  #expect(log.end == .canceled)
  #expect(!log.append(Data([1])))
  log.record(UpstreamHead(status: 200, headers: [:]))
  #expect(log.snapshot == ModelReply(bytes: Data(), upstream: nil, end: .canceled))
}

/// A log let go keeps only its end and its length: a read at any offset gives those alone, with no bytes and no head.
/// One that has not ended is not let go.
@Test(.timeLimit(.minutes(1))) func aLogLetGoGivesItsEndAndLengthAlone() {
  let log = ModelReplyLog(maximumBytes: 100)
  #expect(log.append(Data(repeating: 1, count: 30)))
  log.record(UpstreamHead(status: 200, headers: [:]))
  log.letGo()
  #expect(log.read(from: 30, atMost: 5)?.bytes.count == 0)
  #expect(log.read(from: 0, atMost: 5)?.bytes.count == 5)
  log.end(.completed)
  log.letGo()
  #expect(log.snapshot == ModelReply(bytes: Data(), upstream: nil, end: .completed, letGo: 30))
  #expect(log.snapshot.length == 30)
  for offset in [0, 12, 30, 31] {
    #expect(
      log.read(from: offset, atMost: 5)
        == ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: .completed, length: 30))
  }
  #expect(log.read(from: -1, atMost: 5) == nil)
  log.letGo()
  #expect(log.snapshot.length == 30)
}

/// The head is recorded once, and keeps exactly the four headers a client is given, by their lowercase names.
@Test(.timeLimit(.minutes(1))) func theHeadKeepsOnlyItsFourHeaders() {
  let head = UpstreamHead(
    status: 529,
    headers: [
      "Content-Type": "text/event-stream", "retry-after": "7", "X-Should-Retry": "true",
      "Request-Id": "req_1",
      "set-cookie": "a=b", "x-api-key": "echoed", "anthropic-ratelimit-tokens-remaining": "1",
      "location": "x",
    ])
  #expect(
    head.headers == [
      "content-type": "text/event-stream", "retry-after": "7", "x-should-retry": "true",
      "request-id": "req_1",
    ])
  let log = ModelReplyLog(maximumBytes: 100)
  log.record(head)
  log.record(UpstreamHead(status: 200, headers: [:]))
  #expect(log.snapshot.upstream == head)
}

@Test(.timeLimit(.minutes(1))) func theReplySettingIsThirtyTwoMebibytesByDefault() throws {
  #expect(GatewaySettings().modelReplyMaxBytes == 33_554_432)
  var settings = GatewaySettings()
  // So model_retained_bytes, never less than one reply, allows the largest.
  settings.modelRetainedBytes = GatewaySettings.modelRetainedMaximum
  for (value, allowed) in [(1_048_576, true), (134_217_728, true), (1_048_575, false), (134_217_729, false)] {
    settings.modelReplyMaxBytes = Int64(value)
    #expect((try? settings.validate()) != nil || !allowed)
    #expect((try? settings.validate()) == nil || allowed)
  }
}

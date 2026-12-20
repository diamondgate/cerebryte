import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteSession

// Frames (docs/spec/session.md, "Frames"): every refusal ends the session, and a session that ended opens nothing.

private let request = SessionRequest(method: "GET", path: "/jobs/7")
private let response = SessionResponse(status: 200, contentType: "application/json", body: Data("{}".utf8))

/// Seals a `request` frame straight from the initiator's channel, ignoring whose turn it is, as a peer that breaks
/// the rules could.
private func sealRequest(_ session: InitiatorSession, _ payload: Data? = nil) throws -> Data {
  try session.channel.withLock { channel in
    try channel.seal(.request, payload ?? #require(request.encoded))
  }
}

/// A frame of `type` at the initiator's next counter whose plaintext is `plaintext` exactly, unpadded.
private func sealRaw(
  _ session: InitiatorSession, _ type: FrameType, plaintext: Data, encapsulation: Data? = nil
) throws -> Data {
  try session.channel.withLock { channel in
    let header = FrameHeader(type: type, sessionID: channel.sessionID, counter: UInt32(channel.sent))
    var writer = ByteWriter()
    writer.append(header.encoded)
    if let encapsulation { writer.appendLong(encapsulation) }
    writer.appendLong(try channel.sender.seal(plaintext, authenticating: header.encoded))
    channel.sent += 1
    return writer.bytes
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func framesTravelInOrderBothWays() throws {
  let (initiator, responder) = try SessionFleet().open()
  for index in 0..<5 {
    let request = SessionRequest(
      method: "POST", path: "/jobs/\(index)/cancel", contentType: "application/vnd.cerebryte.signed-object",
      body: Data(repeating: UInt8(index), count: index * 700))
    #expect(try responder.open(try initiator.seal(request)) == .request(request))
    let response = SessionResponse(status: 202 + index)
    #expect(try initiator.open(try responder.seal(response)) == .response(response))
  }
  #expect(initiator.end == nil)
  #expect(responder.end == nil)
}

/// A responder reads the session id a frame names before it opens the frame, and nothing from a header that does not
/// parse.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFramesSessionIDIsReadFromItsHeader() throws {
  let (initiator, _) = try SessionFleet().open()
  let frame = try initiator.seal(request)
  #expect(Frame.sessionID(of: frame) == initiator.sessionID)
  #expect(Frame.sessionID(of: Data(frame.prefix(FrameHeader.count))) == initiator.sessionID)
  #expect(Frame.sessionID(of: Data(frame.prefix(FrameHeader.count - 5))) == nil)
  var otherVersion = frame
  otherVersion[1] = 2
  #expect(Frame.sessionID(of: otherVersion) == nil)
  var unknownType = frame
  unknownType[2] = 9
  #expect(Frame.sessionID(of: unknownType) == nil)
  #expect(Frame.sessionID(of: Data()) == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReplayedFrameEndsTheSession() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.seal(request)
  _ = try responder.open(frame)
  let answer = try responder.seal(response)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(frame) }
  #expect(responder.end == .frameRejected)
  _ = try initiator.open(answer)
  _ = try initiator.seal(request)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try initiator.open(answer) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSkippedFrameEndsTheSession() throws {
  let (initiator, responder) = try SessionFleet().open()
  _ = try sealRequest(initiator)
  let second = try sealRequest(initiator)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(second) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func reorderedFramesEndTheSession() throws {
  let (initiator, responder) = try SessionFleet().open()
  let first = try sealRequest(initiator)
  let second = try sealRequest(initiator)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(second) }
  #expect(throws: SessionFrameError.ended(.frameRejected)) { try responder.open(first) }
}

/// A counter that is not the next one is refused for itself: here the frame was sealed with that header, so it would
/// otherwise open.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFrameSealedUnderAnotherCounterEndsTheSession() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.channel.withLock { channel in
    try Frame.seal(
      #require(request.encoded),
      header: FrameHeader(type: .request, sessionID: channel.sessionID, counter: 5),
      with: &channel.sender)
  }
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(frame) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aTruncatedOrExtendedFrameEndsTheSession() throws {
  let fleet = try SessionFleet()
  let changes: [(Data) -> Data] = [{ $0.dropLast() }, { $0 + Data([0]) }, { $0.prefix(22) }]
  for change in changes {
    let (initiator, responder) = try fleet.open()
    let frame = change(try initiator.seal(request))
    #expect(throws: SessionFrameError.rejected(.malformed)) { try responder.open(frame) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFrameOfAnotherSessionEndsTheSession() throws {
  let fleet = try SessionFleet()
  let (initiator, _) = try fleet.open()
  let (_, responder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.wrongSession)) {
    try responder.open(try initiator.seal(request))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFrameOfAnUnexpectedTypeEndsTheSession() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  _ = try responder.open(try initiator.seal(request))
  // A response sent back to the responder, as a reflecting relay would.
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) {
    try responder.open(try responder.seal(response))
  }

  // A request reflected back to the initiator.
  let (other, _) = try fleet.open()
  let reflected = try other.seal(request)
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) { try other.open(reflected) }

  // A second request before the first is answered.
  let (eager, eagerResponder) = try fleet.open()
  _ = try eagerResponder.open(try eager.seal(request))
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) {
    try eagerResponder.open(try sealRequest(eager))
  }

  // A second finish.
  let (late, lateResponder) = try fleet.open()
  let finish = try sealRaw(late, .finish, plaintext: Data(count: 1024), encapsulation: Data(count: 1120))
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) { try lateResponder.open(finish) }

  let (unknown, unknownResponder) = try fleet.open()
  var retyped = try unknown.seal(request)
  retyped[2] = 9
  #expect(throws: SessionFrameError.rejected(.malformed)) { try unknownResponder.open(retyped) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAlteredHeaderEndsTheSession() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  var closing = try initiator.seal(request)
  closing[2] = 4
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(closing) }
  #expect(responder.end == .frameRejected)

  let (other, otherResponder) = try fleet.open()
  var version = try other.seal(request)
  version[1] = 2
  #expect(throws: SessionFrameError.rejected(.malformed)) { try otherResponder.open(version) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func anAlteredCiphertextEndsTheSession() throws {
  let (initiator, responder) = try SessionFleet().open()
  var frame = try initiator.seal(request)
  frame[40] ^= 1
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(frame) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSessionStaysEndedAfterARefusedFrame() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.seal(request)
  var flipped = frame
  flipped[flipped.count - 1] ^= 1
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(flipped) }
  #expect(throws: SessionFrameError.ended(.frameRejected)) { try responder.open(frame) }
  #expect(throws: SessionFrameError.ended(.frameRejected)) { try responder.seal(response) }
  #expect(responder.close() == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func framesShowOnlyTheirSizeBucket() throws {
  let (initiator, responder) = try SessionFleet().open()
  func frameCount(_ bodyCount: Int) throws -> Int {
    let request = SessionRequest(
      method: "PUT", path: "/prekeys", contentType: "application/octet-stream",
      body: Data(repeating: 0x61, count: bodyCount))
    let frame = try initiator.seal(request)
    #expect(try responder.open(frame) == .request(request))
    _ = try initiator.open(try responder.seal(response))
    return frame.count
  }
  let small = try frameCount(0)
  #expect(small == 23 + 4 + 1024 + 16)
  #expect(try frameCount(900) == small)
  #expect(try frameCount(1000) == small + 1024)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func paddingThatBreaksItsRulesEndsTheSession() throws {
  let fleet = try SessionFleet()
  let payload = try #require(request.encoded)
  var nonzero = try #require(SealedBox.padded(payload))
  nonzero[nonzero.count - 1] = 1
  let tooLong = try #require(SealedBox.padded(payload)) + Data(count: 1024)
  for plaintext in [nonzero, tooLong] {
    let (initiator, responder) = try fleet.open()
    #expect(throws: SessionFrameError.rejected(.invalidPadding)) {
      try responder.open(try sealRaw(initiator, .request, plaintext: plaintext))
    }
  }
  let (initiator, responder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.malformed)) {
    try responder.open(try sealRaw(initiator, .request, plaintext: Data(count: 1023)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aMessageOverTheSizeLimitIsRefused() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  let overhead = 1 + 3 + 4 + 7 + 1 + 24 + 4
  func upload(_ count: Int) -> SessionRequest {
    SessionRequest(
      method: "PUT", path: "/upload", contentType: "application/octet-stream", body: Data(count: count))
  }
  let largest = upload(4 << 20 - 4 - overhead)
  #expect(try #require(largest.encoded).count == 4 << 20 - 4)
  let largestFrame = try initiator.seal(largest)
  // A finish frame is the largest kind, by its encapsulation: a transport can cap its reads at this. The header,
  // the encapsulation's length and its 1120 bytes, the ciphertext's length, 4 MiB of plaintext and the tag.
  #expect(Frame.maximumCount == 4_195_471)
  #expect(largestFrame.count == Frame.maximumCount - 4 - 1120)
  #expect(try responder.open(largestFrame) == .request(largest))
  _ = try initiator.open(try responder.seal(response))
  #expect(throws: SessionFrameError.messageTooLarge) { try initiator.seal(upload(4 << 20 - 3 - overhead)) }
  #expect(initiator.end == nil)

  let (other, otherResponder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.malformed)) {
    try otherResponder.open(try sealRaw(other, .request, plaintext: Data(count: (4 << 20) + 1024)))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCloseEndsTheSessionOnBothSides() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  _ = try responder.open(try initiator.seal(request))
  let close = try #require(responder.close())
  #expect(responder.end == .closed)
  #expect(try initiator.open(close) == .closed)
  #expect(initiator.end == .peerClosed)
  #expect(throws: SessionFrameError.ended(.peerClosed)) { try initiator.seal(request) }
  #expect(initiator.close() == nil)
  #expect(throws: SessionFrameError.ended(.closed)) { try responder.seal(response) }

  let (other, otherResponder) = try fleet.open()
  #expect(try otherResponder.open(try #require(other.close())) == .closed)
  #expect(throws: SessionFrameError.ended(.closed)) { try other.seal(request) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aCloseThatDoesNotOpenIsRefused() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  let genuine = try #require(initiator.close())
  var forged = genuine
  forged.replaceSubrange(27..<forged.count, with: Data(repeating: 0x5A, count: forged.count - 27))
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(forged) }
  #expect(responder.end == .frameRejected)

  let (other, otherResponder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.invalidMessage)) {
    try otherResponder.open(try sealRaw(other, .close, plaintext: try #require(SealedBox.padded(Data([1])))))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func oneExchangeIsInFlightAtATime() throws {
  let (initiator, responder) = try SessionFleet().open()
  #expect(throws: SessionFrameError.outOfTurn) { try responder.seal(response) }
  let frame = try initiator.seal(request)
  #expect(throws: SessionFrameError.outOfTurn) { try initiator.seal(request) }
  _ = try responder.open(frame)
  _ = try responder.seal(response)
  #expect(throws: SessionFrameError.outOfTurn) { try responder.seal(response) }
  #expect(initiator.end == nil)
  #expect(responder.end == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSessionEndsAt2To32FramesInADirection() throws {
  let (initiator, responder) = try SessionFleet().open()
  initiator.channel.withLock { $0.sent = (1 << 32) - 1 }
  let last = try initiator.channel.withLock { channel in try channel.seal(.request, #require(request.encoded))
  }
  #expect(try Frame(parsing: last).header.counter == UInt32.max)
  #expect(throws: SessionFrameError.ended(.frameLimit)) {
    _ = try initiator.channel.withLock { channel in try channel.seal(.request, Data()) }
  }
  #expect(initiator.end == .frameLimit)

  responder.channel.withLock { $0.received = 1 << 32 }
  #expect(throws: SessionFrameError.ended(.frameLimit)) { try responder.open(last) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func messagesThatBreakTheirRulesAreNotSealed() throws {
  let (initiator, responder) = try SessionFleet().open()
  let requests = [
    SessionRequest(method: "get", path: "/jobs"), SessionRequest(method: "", path: "/jobs"),
    SessionRequest(method: "GETGETGETGETGETGE", path: "/jobs"), SessionRequest(method: "GET", path: "jobs"),
    SessionRequest(method: "GET", path: "/jobs?state=a b"), SessionRequest(method: "GET", path: "/jóbs"),
    SessionRequest(method: "POST", path: "/jobs", body: Data("{}".utf8)),
    SessionRequest(method: "POST", path: "/jobs", contentType: "", body: Data()),
    SessionRequest(method: "POST", path: "/jobs", contentType: "text/plain\n"),
  ]
  for request in requests {
    #expect(throws: SessionFrameError.invalidMessage) { try initiator.seal(request) }
  }
  _ = try responder.open(try initiator.seal(request))
  for response in [
    SessionResponse(status: 99), SessionResponse(status: 600), SessionResponse(status: 200, body: Data([1])),
  ] {
    #expect(throws: SessionFrameError.invalidMessage) { try responder.seal(response) }
  }
  #expect(initiator.end == nil)
  #expect(responder.end == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aMessageThatDoesNotParseEndsTheSession() throws {
  let fleet = try SessionFleet()
  let encoded = try #require(request.encoded)
  // A lowercase method: the encoding with its method field replaced.
  var lowercase = Data([3])
  lowercase.append(Data("get".utf8))
  lowercase.append(encoded.dropFirst(4))
  let payloads: [Data] = [Data(), encoded + Data([0]), encoded.dropLast(), lowercase]
  for payload in payloads {
    let (initiator, responder) = try fleet.open()
    #expect(throws: SessionFrameError.rejected(.invalidMessage)) {
      try responder.open(try sealRequest(initiator, payload))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func messagesEncodeAsSpecified() throws {
  let request = SessionRequest(method: "GET", path: "/jobs?limit=5")
  let requestFields = ["03474554", "0000000d2f6a6f62733f6c696d69743d35", "00", "00000000"]
  #expect(try #require(request.encoded).hex == requestFields.joined())
  let response = SessionResponse(status: 404, contentType: "application/problem+json", body: Data("{}".utf8))
  let responseFields = ["0194", "18", Data("application/problem+json".utf8).hex, "00000002", "7b7d"]
  #expect(try #require(response.encoded).hex == responseFields.joined())
  #expect(SessionRequest(parsing: try #require(request.encoded)) == request)
  #expect(SessionResponse(parsing: try #require(response.encoded)) == response)
}

/// A transport reads this many bytes to learn a frame's session.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aFramesHeaderLengthIsPublished() {
  #expect(Frame.headerCount == FrameHeader.count)
}

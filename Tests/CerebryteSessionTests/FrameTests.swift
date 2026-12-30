import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteSession

// Frames (docs/spec/session.md, "Frames"): a frame refused before it opens changes nothing, so the next genuine frame
// opens as if it had not come; one that opens and then breaks the rules ends the session, which then opens nothing.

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

@Test(.timeLimit(.minutes(1))) func framesTravelInOrderBothWays() throws {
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
@Test(.timeLimit(.minutes(1))) func aFramesSessionIDIsReadFromItsHeader() throws {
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

/// A frame's type, session and counter are read from its cleartext header, before it opens, each direction counting
/// its own frames; nothing is read from a header that does not parse.
@Test(.timeLimit(.minutes(1))) func aFramesHeaderIsReadInTheClear() throws {
  let fleet = try SessionFleet()
  let handshake = try fleet.initiator()
  let pending = try fleet.responder().accept(handshake.hello)
  let (initiator, finish) = try handshake.accept(pending.accept)
  let responder = try pending.finish(finish)
  let id = initiator.sessionID
  let finishHeader = try #require(Frame.header(of: finish))
  #expect(finishHeader.type == .finish && finishHeader.sessionID == id && finishHeader.counter == 0)
  let first = try initiator.seal(request)
  #expect(try responder.open(first) == .request(request))
  let answer = try responder.seal(response)
  #expect(try initiator.open(answer) == .response(response))
  let second = try initiator.seal(request)
  let close = try #require(initiator.close())
  let read = [first, answer, second, close].compactMap(Frame.header(of:))
  #expect(read.map(\.type) == [.request, .response, .request, .close])
  #expect(read.map(\.counter) == [1, 0, 2, 3])
  #expect(read.allSatisfy { $0.sessionID == id })
  // A frame no session could open is no frame: one cut short, one with a byte more, and one whose ciphertext is no
  // whole bucket.
  #expect(Frame.header(of: Data(first.prefix(FrameHeader.count))) == nil)
  #expect(Frame.header(of: Data(first.dropLast())) == nil)
  #expect(Frame.header(of: first + Data([0])) == nil)
  #expect(Frame.header(of: Data(finish.prefix(FrameHeader.count + 4 + SealedBox.encapsulationCount))) == nil)
  var shortCiphertext = Data(first.prefix(FrameHeader.count))
  withUnsafeBytes(of: UInt32(SealedBox.bucketCount).bigEndian) { shortCiphertext.append(contentsOf: $0) }
  #expect(Frame.header(of: shortCiphertext + Data(count: SealedBox.bucketCount)) == nil)
  var otherVersion = first
  otherVersion[1] = 2
  #expect(Frame.header(of: otherVersion) == nil)
  var unknownType = first
  unknownType[2] = 9
  #expect(Frame.header(of: unknownType) == nil)
  #expect(Frame.header(of: Data()) == nil)
}

/// One whole exchange more: what shows a session goes on as if a refused frame had not come.
private func exchangeOnce(_ initiator: InitiatorSession, _ responder: ResponderSession) throws {
  #expect(try responder.open(try initiator.seal(request)) == .request(request))
  #expect(try initiator.open(try responder.seal(response)) == .response(response))
}

@Test(.timeLimit(.minutes(1))) func aReplayedFrameIsRefusedAndChangesNothing() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.seal(request)
  _ = try responder.open(frame)
  let answer = try responder.seal(response)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(frame) }
  #expect(responder.end == nil)
  _ = try initiator.open(answer)
  _ = try responder.open(try initiator.seal(request))
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try initiator.open(answer) }
  #expect(initiator.end == nil)
  #expect(try initiator.open(try responder.seal(response)) == .response(response))
  try exchangeOnce(initiator, responder)
}

/// A frame ahead of its turn is refused, and opens once the frames before it have.
@Test(.timeLimit(.minutes(1))) func reorderedFramesAreRefusedAndChangeNothing() throws {
  let (initiator, responder) = try SessionFleet().open()
  let first = try sealRequest(initiator)
  let second = try sealRequest(initiator)
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(second) }
  #expect(responder.end == nil)
  #expect(try responder.open(first) == .request(request))
  _ = try responder.seal(response)
  #expect(try responder.open(second) == .request(request))
}

/// A counter that is not the next one is refused for itself: here the frame was sealed with that header, so it would
/// otherwise open.
@Test(.timeLimit(.minutes(1))) func aFrameSealedUnderAnotherCounterIsRefused() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.channel.withLock { channel in
    try Frame.seal(
      #require(request.encoded),
      header: FrameHeader(type: .request, sessionID: channel.sessionID, counter: 5),
      with: &channel.sender)
  }
  #expect(throws: SessionFrameError.rejected(.counterOutOfOrder)) { try responder.open(frame) }
  #expect(responder.end == nil)
  #expect(responder.channel.withLock { $0.received } == 1)
}

@Test(.timeLimit(.minutes(1))) func aTruncatedOrExtendedFrameIsRefusedAndChangesNothing() throws {
  let fleet = try SessionFleet()
  let changes: [(Data) -> Data] = [{ $0.dropLast() }, { $0 + Data([0]) }, { $0.prefix(22) }]
  for change in changes {
    let (initiator, responder) = try fleet.open()
    let frame = try initiator.seal(request)
    #expect(throws: SessionFrameError.rejected(.malformed)) { try responder.open(change(frame)) }
    #expect(try responder.open(frame) == .request(request))
  }
}

@Test(.timeLimit(.minutes(1))) func aFrameOfAnotherSessionIsRefusedAndChangesNothing() throws {
  let fleet = try SessionFleet()
  let (stranger, _) = try fleet.open()
  let (initiator, responder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.wrongSession)) {
    try responder.open(try stranger.seal(request))
  }
  #expect(responder.end == nil)
  try exchangeOnce(initiator, responder)
}

@Test(.timeLimit(.minutes(1))) func aFrameOfAnUnexpectedTypeIsRefusedAndChangesNothing() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  _ = try responder.open(try initiator.seal(request))
  // A response sent back to the responder, as a reflecting relay would.
  let answer = try responder.seal(response)
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) { try responder.open(answer) }
  #expect(try initiator.open(answer) == .response(response))
  try exchangeOnce(initiator, responder)

  // A request reflected back to the initiator.
  let (other, otherResponder) = try fleet.open()
  let reflected = try other.seal(request)
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) { try other.open(reflected) }
  #expect(try otherResponder.open(reflected) == .request(request))
  #expect(try other.open(try otherResponder.seal(response)) == .response(response))

  // A second request before the first is answered: the first is still answered.
  let (eager, eagerResponder) = try fleet.open()
  _ = try eagerResponder.open(try eager.seal(request))
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) {
    try eagerResponder.open(try sealRequest(eager))
  }
  #expect(try eager.open(try eagerResponder.seal(response)) == .response(response))

  // A second finish.
  let (late, lateResponder) = try fleet.open()
  let finish = try sealRaw(late, .finish, plaintext: Data(count: 1024), encapsulation: Data(count: 1120))
  #expect(throws: SessionFrameError.rejected(.unexpectedType)) { try lateResponder.open(finish) }
  #expect(lateResponder.end == nil)

  let (unknown, unknownResponder) = try fleet.open()
  let frame = try unknown.seal(request)
  var retyped = frame
  retyped[2] = 9
  #expect(throws: SessionFrameError.rejected(.malformed)) { try unknownResponder.open(retyped) }
  #expect(try unknownResponder.open(frame) == .request(request))
}

@Test(.timeLimit(.minutes(1))) func anAlteredHeaderIsRefusedAndChangesNothing() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  let frame = try initiator.seal(request)
  var closing = frame
  closing[2] = 4
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(closing) }
  #expect(responder.end == nil)
  #expect(try responder.open(frame) == .request(request))

  let (other, otherResponder) = try fleet.open()
  let otherFrame = try other.seal(request)
  var version = otherFrame
  version[1] = 2
  #expect(throws: SessionFrameError.rejected(.malformed)) { try otherResponder.open(version) }
  #expect(try otherResponder.open(otherFrame) == .request(request))
}

@Test(.timeLimit(.minutes(1))) func anAlteredCiphertextIsRefusedAndChangesNothing() throws {
  let (initiator, responder) = try SessionFleet().open()
  let frame = try initiator.seal(request)
  var altered = frame
  altered[40] ^= 1
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(altered) }
  #expect(try responder.open(frame) == .request(request))
}

/// A frame that does not open moves neither the counter nor HPKE's sequence number, each way: the genuine frame sealed
/// at that counter opens after any number of altered copies, which it could not under a nonce one ahead.
@Test(.timeLimit(.minutes(1))) func aFailedOpenLeavesTheUnsealCounterWhereItWas() throws {
  let (initiator, responder) = try SessionFleet().open()
  for _ in 0..<3 {
    let frame = try initiator.seal(request)
    for byte in [frame.count - 1, frame.count - 17, 40] {
      var altered = frame
      altered[byte] ^= 1
      let before = responder.channel.withLock { $0.received }
      #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(altered) }
      #expect(responder.channel.withLock { $0.received } == before)
    }
    #expect(try responder.open(frame) == .request(request))

    let answer = try responder.seal(response)
    for byte in [answer.count - 1, answer.count - 17, 40] {
      var altered = answer
      altered[byte] ^= 1
      let before = initiator.channel.withLock { $0.received }
      #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try initiator.open(altered) }
      #expect(initiator.channel.withLock { $0.received } == before)
    }
    #expect(try initiator.open(answer) == .response(response))
  }
  #expect(initiator.end == nil)
  #expect(responder.end == nil)
}

/// A frame that opens and then breaks the rules can come only from the peer, and ends the session for good.
@Test(.timeLimit(.minutes(1))) func aSessionStaysEndedAfterAFrameThatOpenedAndBrokeTheRules() throws {
  let (initiator, responder) = try SessionFleet().open()
  #expect(throws: SessionFrameError.rejected(.invalidMessage)) {
    try responder.open(try sealRequest(initiator, Data()))
  }
  #expect(responder.end == .frameRejected)
  #expect(throws: SessionFrameError.ended(.frameRejected)) { try responder.open(try sealRequest(initiator)) }
  #expect(throws: SessionFrameError.ended(.frameRejected)) { try responder.seal(response) }
  #expect(responder.close() == nil)
}

@Test(.timeLimit(.minutes(1))) func framesShowOnlyTheirSizeBucket() throws {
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

@Test(.timeLimit(.minutes(1))) func paddingThatBreaksItsRulesEndsTheSession() throws {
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
    #expect(responder.end == .frameRejected)
  }
  // Refused before it opens: a ciphertext of no whole bucket.
  let (initiator, responder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.malformed)) {
    try responder.open(try sealRaw(initiator, .request, plaintext: Data(count: 1023)))
  }
  #expect(responder.end == nil)
}

@Test(.timeLimit(.minutes(1))) func aMessageOverTheSizeLimitIsRefused() throws {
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

/// A model gateway's bound on a start body (docs/spec/gateway.md) is the largest padded plaintext, so it never refuses
/// a start body that came in a frame.
@Test(.timeLimit(.minutes(1))) func aModelStartIsBoundedByAFramesPlaintext() {
  #expect(ModelRequestObject.maximumStartSize == Frame.maximumPlaintextCount)
}

@Test(.timeLimit(.minutes(1))) func aCloseEndsTheSessionOnBothSides() throws {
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

@Test(.timeLimit(.minutes(1))) func aCloseThatDoesNotOpenIsRefused() throws {
  let fleet = try SessionFleet()
  let (initiator, responder) = try fleet.open()
  let genuine = try #require(initiator.close())
  var forged = genuine
  forged.replaceSubrange(27..<forged.count, with: Data(repeating: 0x5A, count: forged.count - 27))
  #expect(throws: SessionFrameError.rejected(.unsealFailed)) { try responder.open(forged) }
  #expect(responder.end == nil)
  #expect(try responder.open(genuine) == .closed)
  #expect(responder.end == .peerClosed)

  // A close that opens with a payload is the peer's, and ends the session as refused.
  let (other, otherResponder) = try fleet.open()
  #expect(throws: SessionFrameError.rejected(.invalidMessage)) {
    try otherResponder.open(try sealRaw(other, .close, plaintext: try #require(SealedBox.padded(Data([1])))))
  }
  #expect(otherResponder.end == .frameRejected)
}

@Test(.timeLimit(.minutes(1))) func oneExchangeIsInFlightAtATime() throws {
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

@Test(.timeLimit(.minutes(1))) func aSessionEndsAt2To32FramesInADirection() throws {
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

@Test(.timeLimit(.minutes(1))) func messagesThatBreakTheirRulesAreNotSealed() throws {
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

@Test(.timeLimit(.minutes(1))) func aMessageThatDoesNotParseEndsTheSession() throws {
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
    #expect(responder.end == .frameRejected)
  }
}

@Test(.timeLimit(.minutes(1))) func messagesEncodeAsSpecified() throws {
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
@Test(.timeLimit(.minutes(1))) func aFramesHeaderLengthIsPublished() {
  #expect(Frame.headerCount == FrameHeader.count)
}

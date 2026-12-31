import CerebryteProtocol
import Foundation
import Testing

// The link message codec's encoding side and the outcome of each refusal. Decoding is pinned by the vectors in
// LinkFrameVectorTests.swift.

private let sessionID = Data(repeating: 0xA5, count: 16)

@Test(.timeLimit(.minutes(1))) func linkMessageRefusesToEncodeWhatItWouldNotDecode() {
  #expect(throws: LinkMessageError.zeroRequestID) { try LinkMessage.ping(requestID: 0, .ask).encoded() }
  #expect(throws: LinkMessageError.zeroRequestID) {
    try LinkMessage.hello(requestID: 0, origin: .direct, sessionHello: Data()).encoded()
  }
  #expect(throws: LinkMessageError.zeroRequestID) {
    try LinkMessage.ended(requestID: 0, sessionID: sessionID, reason: "idle").encoded()
  }
  for reason in ["", "peer closed", "caf\u{e9}", String(repeating: "z", count: 256)] {
    #expect(throws: LinkMessageError.invalidReason, "\(reason)") {
      try LinkMessage.ended(requestID: 1, sessionID: sessionID, reason: reason).encoded()
    }
  }
  for count in [0, 15, 17] {
    #expect(throws: LinkMessageError.payloadLength, "\(count)") {
      try LinkMessage.ended(requestID: 1, sessionID: Data(count: count), reason: "idle").encoded()
    }
  }
  let room = LinkMessage.maximumCount - LinkMessage.headerCount
  #expect(throws: LinkMessageError.tooLarge) {
    try LinkMessage.frame(requestID: 1, Data(count: room + 1)).encoded()
  }
  #expect(throws: LinkMessageError.tooLarge) { try LinkMessage.signIn(Data(count: room + 1)).encoded() }
  #expect(throws: LinkMessageError.passedSignInWithBody) {
    try LinkMessage.signInAnswer(LinkReply(status: 200, body: Data("{}".utf8))).encoded()
  }
}

/// A reply holds a final HTTP status: nothing below 200 or above 599 is sent, whichever kind carries it.
@Test(.timeLimit(.minutes(1))) func linkMessageRefusesToEncodeAReplyStatusOutsideItsRange() throws {
  let replies: [(UInt16) -> LinkMessage] = [
    { .signInAnswer(LinkReply(status: $0, body: Data("{}".utf8))) },
    { .accept(requestID: 1, LinkReply(status: $0, body: Data())) },
    { .answer(requestID: 1, LinkReply(status: $0, body: Data())) },
  ]
  for reply in replies {
    for status: UInt16 in [0, 99, 199, 600, .max] {
      #expect(throws: LinkMessageError.statusOutOfRange, "\(status)") { try reply(status).encoded() }
    }
    for status: UInt16 in [201, 599] { #expect(throws: Never.self) { try reply(status).encoded() } }
  }
  #expect(LinkReply.statusRange == 200...599)
}

@Test(.timeLimit(.minutes(1))) func linkEndReasonsAreTheDecidedNames() {
  #expect(
    LinkEndReason.allCases.map(\.rawValue) == [
      "peer_closed", "closed", "frame_rejected", "frame_limit", "idle", "aged", "roster_changed", "evicted",
      "clock_reset", "answer_lost",
    ])
}

/// The session spec's end names are the dialer's; evicting, a clock reset and a lost answer the listener's; the rest
/// either side's, as is a reason no party knows yet.
@Test(.timeLimit(.minutes(1))) func linkEndReasonsAreSentByTheDecidedSides() {
  #expect(
    LinkEndReason.allCases.filter { $0.sender == .dialer } == [
      .peerClosed, .closed, .frameRejected, .frameLimit,
    ])
  #expect(LinkEndReason.allCases.filter { $0.sender == .listener } == [.evicted, .clockReset, .answerLost])
  #expect(LinkEndReason.allCases.filter { $0.sender == nil } == [.idle, .aged, .rosterChanged])
  for reason in LinkEndReason.allCases {
    #expect(LinkEndReason.mayBeSent(reason.rawValue, by: .dialer) == (reason.sender != .listener))
    #expect(LinkEndReason.mayBeSent(reason.rawValue, by: .listener) == (reason.sender != .dialer))
  }
  #expect(LinkEndReason.mayBeSent("a_later_reason", by: .dialer))
  #expect(LinkEndReason.mayBeSent("a_later_reason", by: .listener))
}

/// The close codes an endpoint may send are the RFC's and IANA's, and those registered or private above them; each
/// just outside them is not, and every code the link closes with is one.
@Test(.timeLimit(.minutes(1))) func linkCloseCodesMayBeSentAsTheRFCSays() {
  for code: UInt16 in [1000, 1001, 1002, 1003, 1007, 1010, 1014, 3000, 4999] {
    #expect(LinkCloseCode.mayBeSent(code), "\(code)")
  }
  for code: UInt16 in [0, 999, 1004, 1005, 1006, 1015, 2999, 5000, .max] {
    #expect(!LinkCloseCode.mayBeSent(code), "\(code)")
  }
  for code in LinkCloseCode.allCases { #expect(LinkCloseCode.mayBeSent(code.rawValue)) }
}

@Test(.timeLimit(.minutes(1))) func linkMessageSizeIsTheHeaderAFrameAndItsMargin() throws {
  #expect(LinkMessage.maximumCount == 9 + 4_194_304 + 65_536)
  let room = LinkMessage.maximumCount - LinkMessage.headerCount
  #expect(try LinkMessage.frame(requestID: 1, Data(count: room)).encoded().count == LinkMessage.maximumCount)
}

@Test(.timeLimit(.minutes(1))) func linkMessageRefusalsCloseOrRefuseAsSpecified() {
  #expect(LinkMessageError.tooLarge.outcome == .close(.tooLarge))
  for error: LinkMessageError in [
    .shortHeader, .unknownKind, .signInRequestID, .zeroRequestID, .payloadLength, .unknownPingFlag,
    .truncatedReason, .invalidReason, .trailingBytes, .passedSignInWithBody, .statusOutOfRange,
  ] {
    #expect(error.outcome == .close(.protocolError), "\(error)")
  }
  #expect(
    LinkMessageError.unknownOrigin(requestID: 9).outcome
      == .refusedInAccept(requestID: 9, status: 400, reason: "invalid_body"))
  #expect(LinkCloseCode.allCases.map(\.rawValue) == [1000, 1002, 1003, 1008, 1009])
}

/// Bytes written out by hand, so an encoder and decoder that agreed on a wrong layout would still fail.
@Test(.timeLimit(.minutes(1))) func linkMessageLayoutIsBigEndianAndInOrder() throws {
  let id: [UInt8] = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]
  let ended = Data([5] + id) + sessionID + Data([4]) + Data("idle".utf8)
  let message = LinkMessage.ended(requestID: 0x0102_0304_0506_0708, sessionID: sessionID, reason: "idle")
  #expect(try message.encoded() == ended)
  #expect(try LinkMessage(decoding: ended, sentBy: .dialer) == message)
  let hello = Data([1] + id + [2]) + Data("h".utf8)
  #expect(
    try LinkMessage(decoding: hello, sentBy: .listener)
      == .hello(requestID: 0x0102_0304_0506_0708, origin: .relay, sessionHello: Data("h".utf8)))
  let answer = Data([4] + id + [0x01, 0x93]) + Data("p".utf8)
  #expect(
    try LinkMessage(decoding: answer, sentBy: .dialer)
      == .answer(requestID: 0x0102_0304_0506_0708, LinkReply(status: 403, body: Data("p".utf8))))
  #expect(try LinkMessage.ping(requestID: 0x0102_0304_0506_0708, .echo).encoded() == Data([6] + id + [1]))
}

@Test(.timeLimit(.minutes(1))) func linkMessageKindZeroReadsByItsSender() throws {
  let bytes = Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 200])
  #expect(try LinkMessage(decoding: bytes, sentBy: .dialer) == .signIn(Data([0, 200])))
  #expect(
    try LinkMessage(decoding: bytes, sentBy: .listener) == .signInAnswer(LinkReply(status: 200, body: Data()))
  )
}

@Test(.timeLimit(.minutes(1))) func linkMessageKeepsAnUnknownEndReason() throws {
  let message = LinkMessage.ended(requestID: 3, sessionID: sessionID, reason: "a_later_reason")
  let decoded = try LinkMessage(decoding: try message.encoded(), sentBy: .listener)
  #expect(decoded == message)
  guard case .ended(_, _, let reason) = decoded else { return }
  #expect(LinkEndReason(rawValue: reason) == nil)
}

@Test(.timeLimit(.minutes(1))) func linkConstantsAreTheDecidedValues() {
  #expect(Link.gatewayPath == "/gateway/link")
  #expect(Link.subprotocol == "cerebryte-link.v1")
  #expect(Link.pingAfterSeconds == 20)
  #expect(Link.silenceLimitSeconds == 60)
  #expect(Link.defaultExchangesInFlight == 64)
  #expect(Link.exchangesInFlightRange == 8...1_024)
  #expect(Link.exchangesInFlightRange.contains(Link.defaultExchangesInFlight))
}

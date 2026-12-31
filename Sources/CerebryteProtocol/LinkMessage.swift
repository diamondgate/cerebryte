import Foundation

/// A link's constants (docs/spec/link.md): its WebSocket upgrade, its timings and the listener's limit on exchanges.
public enum Link {
  /// The path of the gateway link's WebSocket upgrade on the coordinator's listener.
  public static let gatewayPath = "/gateway/link"
  /// The WebSocket subprotocol the upgrade must name.
  public static let subprotocol = "cerebryte-link.v1"
  /// Seconds with no message from the other side after which a side sends a ping.
  public static let pingAfterSeconds: Int64 = 20
  /// Seconds with no message from the other side after which a side closes the link, with
  /// ``LinkCloseCode/normal``: silence is not a protocol error.
  public static let silenceLimitSeconds: Int64 = 60
  /// Exchanges in flight on one link at most: a hello waiting for its accept, or a frame for its answer. A listener
  /// setting, with this default.
  public static let defaultExchangesInFlight: Int64 = 64
  /// The range the listener's setting for exchanges in flight may take.
  public static let exchangesInFlightRange: ClosedRange<Int64> = 8...1_024
}

/// The WebSocket close codes a link closes with ([RFC 6455 §7.4.1](https://www.rfc-editor.org/rfc/rfc6455#section-7.4.1)).
public enum LinkCloseCode: UInt16, CaseIterable, Sendable {
  /// A normal close: a link a newer sign-in replaces, or one silent for ``Link/silenceLimitSeconds``.
  case normal = 1000
  /// A message that breaks the framing, or a kind, or an `ended` of a reason, from the side that does not send it.
  case protocolError = 1002
  /// A text WebSocket message: every link message is binary.
  case textMessage = 1003
  /// A refused sign-in, or a permission the dialer has lost.
  case refused = 1008
  /// A message over ``LinkMessage/maximumCount``.
  case tooLarge = 1009

  /// Whether an endpoint may send `code` in a close (RFC 6455 §7.4): the codes defined for it or since registered
  /// with IANA, and those registered or private above them. A side answers a close of any other code with
  /// ``protocolError``.
  public static func mayBeSent(_ code: UInt16) -> Bool {
    [1000...1003, 1007...1014, 3000...4999].contains { $0.contains(code) }
  }
}

/// A link's two roles. The listener forwards; the dialer answers.
public enum LinkRole: Sendable {
  case listener
  case dialer
}

/// The kind byte that starts every link message.
public enum LinkMessageKind: UInt8, CaseIterable, Sendable {
  case signIn = 0
  case hello = 1
  case accept = 2
  case frame = 3
  case answer = 4
  case ended = 5
  case ping = 6
}

/// The listener origin a routed session opened on, as the byte before a hello's `session-hello`.
public enum LinkOrigin: UInt8, CaseIterable, Sendable {
  case direct = 1
  case relay = 2
}

/// A ping's one byte: an ask, or the echo of one.
public enum LinkPing: UInt8, CaseIterable, Sendable {
  case ask = 0
  case echo = 1
}

/// The end reasons an `ended` carries today. A receiver keeps any other token as an end with no further meaning, so
/// a later name does not break an older party. Beyond the side that may send it (``sender``), no reason changes what
/// either side does.
public enum LinkEndReason: String, CaseIterable, Sendable {
  case peerClosed = "peer_closed"
  case closed
  case frameRejected = "frame_rejected"
  case frameLimit = "frame_limit"
  case idle
  case aged
  case rosterChanged = "roster_changed"
  /// Ended to make room for another session of its initiator, at the limit of sessions per identity.
  case evicted
  /// Ended as the listener's clock was reset: every session ends in the reset's quarantine.
  case clockReset = "clock_reset"
  /// Ended as no answer came, within the listener's wait, to a frame of it the listener wrote on a link that stayed
  /// up: neither side can know whether the frame opened.
  case answerLost = "answer_lost"

  /// The one side that ends a session for this reason, or nil when either may. The listener never seals or opens a
  /// routed frame, so the session spec's end names are the dialer's; only the listener evicts, resets its clock or
  /// loses an answer.
  public var sender: LinkRole? {
    switch self {
    case .peerClosed, .closed, .frameRejected, .frameLimit: .dialer
    case .evicted, .clockReset, .answerLost: .listener
    case .idle, .aged, .rosterChanged: nil
    }
  }

  /// Whether `side` may send an `ended` of `reason`. A reason this party does not know may come from either side.
  public static func mayBeSent(_ reason: String, by side: LinkRole) -> Bool {
    guard let sender = LinkEndReason(rawValue: reason)?.sender else { return true }
    return sender == side
  }
}

/// `u16 status || body`: a sign-in's answer, an accept, or an answer. The status and body are those of the HTTP
/// operation the exchange stands for.
public struct LinkReply: Equatable, Sendable {
  /// The statuses a reply may carry: no HTTP status below 200 is a final answer, and none is above 599.
  public static let statusRange: ClosedRange<UInt16> = 200...599

  public var status: UInt16
  public var body: Data

  public init(status: UInt16, body: Data) {
    self.status = status
    self.body = body
  }
}

/// One link message: `u8 kind || u64 request_id || payload` (docs/spec/link.md, "Messages"). The codec checks the
/// framing only. What the payload holds, a signed object, a session frame or a Problem, is checked by whoever acts
/// on it.
public enum LinkMessage: Equatable, Sendable {
  /// The kind and the request id.
  public static let headerCount = 9
  /// Bytes of one message at most: the header, one session frame's 4 MiB, and 64 KiB for a hello, an accept or a
  /// Problem.
  public static let maximumCount = headerCount + (4 << 20) + (64 << 10)
  /// The length of the session id an `ended` names.
  public static let sessionIDCount = 16

  /// The dialer's first message, kind 0 with request id 0: its sign-in object, as signed.
  case signIn(Data)
  /// The listener's answer to the sign-in, kind 0 with request id 0: 200 with no body, or the refusal's Problem.
  case signInAnswer(LinkReply)
  /// A routed `session-hello`, as received, with the origin it opened on.
  case hello(requestID: UInt64, origin: LinkOrigin, sessionHello: Data)
  /// The answer to a hello, with its request id.
  case accept(requestID: UInt64, LinkReply)
  /// A routed finish, frame or close, as received.
  case frame(requestID: UInt64, Data)
  /// The answer to a frame, with its request id.
  case answer(requestID: UInt64, LinkReply)
  /// A routed session ended by the sender, with the request id of the hello that opened it. `reason` is a token,
  /// one of ``LinkEndReason`` or a name this side does not know.
  case ended(requestID: UInt64, sessionID: Data, reason: String)
  /// A ping, or the echo of one with the asking ping's id.
  case ping(requestID: UInt64, LinkPing)

  public var kind: LinkMessageKind {
    switch self {
    case .signIn, .signInAnswer: .signIn
    case .hello: .hello
    case .accept: .accept
    case .frame: .frame
    case .answer: .answer
    case .ended: .ended
    case .ping: .ping
    }
  }

  /// 0 for a sign-in and its answer, and never 0 otherwise.
  public var requestID: UInt64 {
    switch self {
    case .signIn, .signInAnswer: 0
    case .hello(let id, _, _), .accept(let id, _), .frame(let id, _), .answer(let id, _),
      .ended(let id, _, _),
      .ping(let id, _):
      id
    }
  }

  /// The message's bytes. Refuses a message its decoder would refuse.
  public func encoded() throws(LinkMessageError) -> Data {
    if kind != .signIn, requestID == 0 { throw .zeroRequestID }
    if let reply, !LinkReply.statusRange.contains(reply.status) { throw .statusOutOfRange }
    if case .signInAnswer(let reply) = self, !Self.isAnswerLayout(reply) { throw .passedSignInWithBody }
    var writer = ByteWriter()
    writer.append(kind.rawValue)
    writer.append(requestID)
    switch self {
    case .signIn(let object): writer.append(object)
    case .signInAnswer(let reply), .accept(_, let reply), .answer(_, let reply):
      writer.append(reply.status)
      writer.append(reply.body)
    case .hello(_, let origin, let sessionHello):
      writer.append(origin.rawValue)
      writer.append(sessionHello)
    case .frame(_, let frame): writer.append(frame)
    case .ended(_, let sessionID, let reason):
      guard sessionID.count == Self.sessionIDCount else { throw .payloadLength }
      guard Token.isValid(reason) else { throw .invalidReason }
      writer.append(sessionID)
      writer.appendShort(Data(reason.utf8))
    case .ping(_, let ping): writer.append(ping.rawValue)
    }
    guard writer.bytes.count <= Self.maximumCount else { throw .tooLarge }
    return writer.bytes
  }

  /// Decodes one message `sender` sent. Only a kind 0 message reads by its sender: the dialer's is its sign-in, the
  /// listener's the sign-in's answer. Every other kind is read from either side: the link refuses a kind, or an
  /// `ended` of a reason (``LinkEndReason/mayBeSent(_:by:)``), from the side that does not send it as a protocol
  /// error, and enforces when a sign-in may come.
  ///
  /// The size is checked first, before any of the message is read, then the header, then the payload.
  public init(decoding data: Data, sentBy sender: LinkRole) throws(LinkMessageError) {
    guard data.count <= Self.maximumCount else { throw .tooLarge }
    var reader = ByteReader(data)
    guard let kindByte = reader.read(UInt8.self), let requestID = reader.read(UInt64.self) else {
      throw .shortHeader
    }
    guard let kind = LinkMessageKind(rawValue: kindByte) else { throw .unknownKind }
    if kind == .signIn {
      guard requestID == 0 else { throw .signInRequestID }
    } else if requestID == 0 {
      throw .zeroRequestID
    }
    let payload = Data(data.dropFirst(Self.headerCount))
    switch kind {
    case .signIn:
      switch sender {
      case .dialer: self = .signIn(payload)
      case .listener:
        let reply = try Self.reply(payload)
        guard Self.isAnswerLayout(reply) else { throw .passedSignInWithBody }
        self = .signInAnswer(reply)
      }
    case .hello:
      guard let originByte = payload.first else { throw .payloadLength }
      guard let origin = LinkOrigin(rawValue: originByte) else { throw .unknownOrigin(requestID: requestID) }
      self = .hello(requestID: requestID, origin: origin, sessionHello: Data(payload.dropFirst()))
    case .accept: self = .accept(requestID: requestID, try Self.reply(payload))
    case .frame: self = .frame(requestID: requestID, payload)
    case .answer: self = .answer(requestID: requestID, try Self.reply(payload))
    case .ended:
      guard payload.count > Self.sessionIDCount else { throw .payloadLength }
      var fields = ByteReader(payload)
      guard let sessionID = fields.read(count: Self.sessionIDCount), let reason = fields.readShort() else {
        throw .truncatedReason
      }
      guard Token.isValid(reason) else { throw .invalidReason }
      guard fields.isAtEnd else { throw .trailingBytes }
      self = .ended(
        requestID: requestID, sessionID: sessionID, reason: String(decoding: reason, as: UTF8.self))
    case .ping:
      guard payload.count == 1, let flag = payload.first else { throw .payloadLength }
      guard let ping = LinkPing(rawValue: flag) else { throw .unknownPingFlag }
      self = .ping(requestID: requestID, ping)
    }
  }

  /// The reply a sign-in's answer, an accept or an answer carries.
  private var reply: LinkReply? {
    switch self {
    case .signInAnswer(let reply), .accept(_, let reply), .answer(_, let reply): reply
    case .signIn, .hello, .frame, .ended, .ping: nil
    }
  }

  /// A sign-in that passes is answered 200 with no body.
  private static func isAnswerLayout(_ reply: LinkReply) -> Bool { reply.status != 200 || reply.body.isEmpty }

  private static func reply(_ payload: Data) throws(LinkMessageError) -> LinkReply {
    var reader = ByteReader(payload)
    guard let status = reader.read(UInt16.self) else { throw .payloadLength }
    guard LinkReply.statusRange.contains(status) else { throw .statusOutOfRange }
    return LinkReply(status: status, body: Data(payload.dropFirst(2)))
  }
}

/// Why a link message was refused, and what the receiver then does: ``outcome``.
public enum LinkMessageError: Error, Equatable, Sendable {
  /// Over ``LinkMessage/maximumCount``.
  case tooLarge
  /// Shorter than the 9-byte header.
  case shortHeader
  /// A kind byte with no ``LinkMessageKind``.
  case unknownKind
  /// Kind 0 with a request id other than 0.
  case signInRequestID
  /// Request id 0 on a kind other than 0.
  case zeroRequestID
  /// A payload whose length no message of its kind has: a hello with no origin byte, a reply shorter than its
  /// status, an `ended` with no room for its session id and reason, or a ping of other than one byte. Encoding, an
  /// `ended` whose session id is not 16 bytes.
  case payloadLength
  /// A ping byte other than 0 or 1.
  case unknownPingFlag
  /// An `ended` whose reason's length runs past the payload.
  case truncatedReason
  /// An `ended` whose reason is not a token.
  case invalidReason
  /// Bytes after an `ended`'s reason.
  case trailingBytes
  /// A sign-in's answer of 200 with a body: a sign-in that passes is answered with none.
  case passedSignInWithBody
  /// A sign-in's answer, an accept or an answer whose status is outside ``LinkReply/statusRange``.
  case statusOutOfRange
  /// A hello whose origin byte is neither 1 nor 2. It is refused in its accept with 400 and a Problem whose reason
  /// is `invalid_body`, and the link stays open.
  case unknownOrigin(requestID: UInt64)

  public var outcome: LinkMessageOutcome {
    switch self {
    case .tooLarge: .close(.tooLarge)
    // Its framing is sound, but its origin is not an allowed value, as `invalid_body` says of a signed body.
    case .unknownOrigin(let requestID):
      .refusedInAccept(requestID: requestID, status: 400, reason: "invalid_body")
    case .shortHeader, .unknownKind, .signInRequestID, .zeroRequestID, .payloadLength, .unknownPingFlag,
      .truncatedReason, .invalidReason, .trailingBytes, .passedSignInWithBody, .statusOutOfRange:
      .close(.protocolError)
    }
  }
}

/// What the receiver of a refused message does.
public enum LinkMessageOutcome: Equatable, Sendable {
  /// It closes the link with this code.
  case close(LinkCloseCode)
  /// It answers the hello with an accept of this status, holding a Problem with this reason, and the link stays
  /// open.
  case refusedInAccept(requestID: UInt64, status: UInt16, reason: String)
}

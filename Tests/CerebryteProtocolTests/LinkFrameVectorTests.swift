import CerebryteProtocol
import Foundation
import Testing

// Link message vectors (spec/vectors/link-frames.json, docs/spec/link.md, "Messages"). The file holds no keys, so it
// is generated deterministically. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func linkFrameVectorsDecodeAndEncodeAsSpecified() throws {
  #expect(try LinkFrameVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1))) func linkFrameVectorsAreTheGeneratorsOutput() throws {
  #expect(
    try LinkFrameVectorFile.encoded(LinkFrameVectorGenerator.file())
      == Data(contentsOf: LinkFrameVectorFile.url))
}

/// Each generated refusal is the decoder's error for its bytes, not only its outcome: so every check has a vector
/// that reaches it, and not another check's.
@Test(.timeLimit(.minutes(1))) func linkFrameVectorsReachTheirOwnCheck() throws {
  for generated in LinkFrameVectorGenerator.cases() {
    guard let expected = generated.error else { continue }
    #expect(
      throws: expected, "\(generated.vector.name)",
      performing: {
        try LinkMessage(decoding: try generated.vector.bytes(), sentBy: try generated.vector.sender())
      })
  }
}

@Test(.timeLimit(.minutes(1))) func linkFrameVectorsCoverEveryCheckAndValue() throws {
  let generated = LinkFrameVectorGenerator.cases()
  let errors = generated.compactMap(\.error)
  #expect(Set(errors.map(ordinal)) == Set(0...12), "a decoder check has no vector")
  let names = Set(generated.map(\.vector.name))
  for kind in LinkMessageKind.allCases where kind != .signIn {
    #expect(names.contains("\(name(of: kind))-zero-id"), "no vector gives a \(kind) request id 0")
  }
  let decoded = try generated.compactMap { generated -> LinkMessage? in
    guard generated.error == nil else { return nil }
    return try LinkMessage(decoding: try generated.vector.bytes(), sentBy: try generated.vector.sender())
  }
  #expect(decoded.contains { if case .signIn = $0 { true } else { false } })
  #expect(decoded.contains { if case .signInAnswer = $0 { true } else { false } })
  #expect(Set(decoded.map(\.kind)) == Set(LinkMessageKind.allCases))
  for origin in LinkOrigin.allCases {
    #expect(decoded.contains { if case .hello(_, origin, _) = $0 { true } else { false } }, "\(origin)")
  }
  for ping in LinkPing.allCases {
    #expect(decoded.contains { if case .ping(_, ping) = $0 { true } else { false } }, "\(ping)")
  }
  for reason in LinkEndReason.allCases {
    #expect(
      decoded.contains { if case .ended(_, _, reason.rawValue) = $0 { true } else { false } }, "\(reason)")
  }
  // Each kind that carries a reply, at both ends of the statuses it may carry and just past each.
  let replies = decoded.compactMap { message -> (LinkMessageKind, UInt16)? in
    switch message {
    case .signInAnswer(let reply), .accept(_, let reply), .answer(_, let reply): (message.kind, reply.status)
    default: nil
    }
  }
  let refusedStatuses = generated.filter { $0.error == .statusOutOfRange }.map(\.vector.name)
  for kind in [LinkMessageKind.signIn, .accept, .answer] {
    for status in [LinkReply.statusRange.lowerBound, LinkReply.statusRange.upperBound] {
      #expect(replies.contains { $0 == (kind, status) }, "no \(kind) of status \(status) decodes")
    }
    for status in [0, 199, 600] {
      #expect(
        refusedStatuses.contains("\(replyName(of: kind))-status-\(status)"), "\(kind) of status \(status)")
    }
  }
}

/// An exhaustive switch: a case added to ``LinkMessageError`` stops the build until it has an ordinal. Give it the
/// next one and widen the range the coverage test expects, and that test fails until a vector reaches it.
private func ordinal(_ error: LinkMessageError) -> Int {
  switch error {
  case .tooLarge: 0
  case .shortHeader: 1
  case .unknownKind: 2
  case .signInRequestID: 3
  case .zeroRequestID: 4
  case .payloadLength: 5
  case .unknownPingFlag: 6
  case .truncatedReason: 7
  case .invalidReason: 8
  case .trailingBytes: 9
  case .unknownOrigin: 10
  case .passedSignInWithBody: 11
  case .statusOutOfRange: 12
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeLinkFrameVectors() throws {
  try LinkFrameVectorFile.encoded(LinkFrameVectorGenerator.file()).write(to: LinkFrameVectorFile.url)
}

// MARK: - File format

struct LinkFrameVectorFile: Codable {
  static let url = vectorURL("link-frames.json")

  var description: String
  var constants: LinkFrameVectorConstants
  var cases: [LinkFrameVectorCase]

  static func load() throws -> LinkFrameVectorFile {
    try JSONDecoder().decode(LinkFrameVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: LinkFrameVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() throws -> [String] {
    var found: [String] = []
    if constants != .engine { found.append("constants differ from the engine's") }
    for vector in cases {
      let bytes = try vector.bytes()
      let sender = try vector.sender()
      let result = Result { () throws(LinkMessageError) in try LinkMessage(decoding: bytes, sentBy: sender) }
      switch (vector.expect, result) {
      case ("decoded", .success(let message)):
        guard let fields = vector.decoded else {
          found.append("\(vector.name): no decoded fields")
          continue
        }
        let expected = try fields.message(zeroFill: vector.zeroFill ?? 0)
        if message != expected { found.append("\(vector.name): decoded another message") }
        if try expected.encoded() != bytes { found.append("\(vector.name): encodes to other bytes") }
      case ("closed", .failure(let error)):
        if error.outcome != vector.closeCode.flatMap(LinkCloseCode.init).map(LinkMessageOutcome.close) {
          found.append("\(vector.name): expected close \(vector.closeCode ?? 0), got \(error.outcome)")
        }
      case ("refused", .failure(let error)):
        let expected = LinkMessageOutcome.refusedInAccept(
          requestID: try parsedRequestID(vector.requestID), status: vector.status ?? 0,
          reason: try required(vector.reason, "reason"))
        if error.outcome != expected {
          found.append("\(vector.name): expected \(expected), got \(error.outcome)")
        }
      case (let expect, .success): found.append("\(vector.name): expected \(expect), decoded")
      case (let expect, .failure(let error)):
        found.append("\(vector.name): expected \(expect), got \(error.outcome)")
      }
    }
    return found
  }
}

struct LinkFrameVectorConstants: Codable, Equatable {
  struct Range: Codable, Equatable {
    var `default`: Int64
    var minimum: Int64
    var maximum: Int64
  }

  var gatewayPath: String
  var subprotocol: String
  var pingAfterSeconds: Int64
  var silenceLimitSeconds: Int64
  var headerBytes: Int
  var maximumMessageBytes: Int
  var exchangesInFlight: Range
  var kinds: [String: UInt8]
  var origins: [String: UInt8]
  var pingFlags: [String: UInt8]
  var endReasons: [String]
  var closeCodes: [String: UInt16]

  enum CodingKeys: String, CodingKey {
    case gatewayPath = "gateway_path"
    case subprotocol
    case pingAfterSeconds = "ping_after_seconds"
    case silenceLimitSeconds = "silence_limit_seconds"
    case headerBytes = "header_bytes"
    case maximumMessageBytes = "maximum_message_bytes"
    case exchangesInFlight = "exchanges_in_flight"
    case kinds, origins
    case pingFlags = "ping_flags"
    case endReasons = "end_reasons"
    case closeCodes = "close_codes"
  }

  static var engine: LinkFrameVectorConstants {
    LinkFrameVectorConstants(
      gatewayPath: Link.gatewayPath, subprotocol: Link.subprotocol, pingAfterSeconds: Link.pingAfterSeconds,
      silenceLimitSeconds: Link.silenceLimitSeconds, headerBytes: LinkMessage.headerCount,
      maximumMessageBytes: LinkMessage.maximumCount,
      exchangesInFlight: Range(
        default: Link.defaultExchangesInFlight, minimum: Link.exchangesInFlightRange.lowerBound,
        maximum: Link.exchangesInFlightRange.upperBound),
      kinds: Dictionary(uniqueKeysWithValues: LinkMessageKind.allCases.map { (name(of: $0), $0.rawValue) }),
      origins: Dictionary(uniqueKeysWithValues: LinkOrigin.allCases.map { (name(of: $0), $0.rawValue) }),
      pingFlags: Dictionary(uniqueKeysWithValues: LinkPing.allCases.map { (name(of: $0), $0.rawValue) }),
      endReasons: LinkEndReason.allCases.map(\.rawValue),
      closeCodes: Dictionary(uniqueKeysWithValues: LinkCloseCode.allCases.map { (name(of: $0), $0.rawValue) })
    )
  }
}

struct LinkFrameVectorCase: Codable {
  var name: String
  var description: String
  /// "listener" or "dialer": who sent the message.
  var sentBy: String
  /// The message, hex, then `zero_fill` zero bytes when present.
  var message: String
  var zeroFill: Int?
  /// "decoded", "closed" with `close_code`, or "refused" with `request_id`, `status` and `reason`: answered by an
  /// accept holding a Problem with that reason.
  var expect: String
  var decoded: LinkFrameVectorFields?
  var closeCode: UInt16?
  var requestID: String?
  var status: UInt16?
  var reason: String?

  enum CodingKeys: String, CodingKey {
    case name, description
    case sentBy = "sent_by"
    case message
    case zeroFill = "zero_fill"
    case expect, decoded
    case closeCode = "close_code"
    case requestID = "request_id"
    case status, reason
  }

  func bytes() throws -> Data {
    try hexBytes(message) + Data(count: zeroFill ?? 0)
  }

  func sender() throws -> LinkRole {
    switch sentBy {
    case "listener": .listener
    case "dialer": .dialer
    default: throw VectorError(description: "\(name): sent_by \(sentBy)")
    }
  }
}

/// A decoded message's fields. Byte fields are hex; the one that runs to the message's end is followed by the case's
/// `zero_fill` zero bytes. The request id is a decimal string, since a u64 is past what JSON numbers hold exactly.
struct LinkFrameVectorFields: Codable {
  var kind: String
  var requestID: String
  /// A sign-in: its object.
  var object: String?
  /// A sign-in's answer, an accept or an answer.
  var status: UInt16?
  var body: String?
  /// A hello.
  var origin: UInt8?
  var sessionHello: String?
  /// A frame.
  var frame: String?
  /// An `ended`.
  var sessionID: String?
  var reason: String?
  /// A ping.
  var flag: UInt8?

  enum CodingKeys: String, CodingKey {
    case kind
    case requestID = "request_id"
    case object, status, body, origin
    case sessionHello = "session_hello"
    case frame
    case sessionID = "session_id"
    case reason, flag
  }

  init(_ message: LinkMessage, zeroFill: Int) {
    kind = name(of: message.kind)
    requestID = String(message.requestID)
    func trimmed(_ data: Data) -> String { Data(data.dropLast(zeroFill)).hex }
    switch message {
    case .signIn(let signIn): object = trimmed(signIn)
    case .signInAnswer(let reply), .accept(_, let reply), .answer(_, let reply):
      status = reply.status
      body = trimmed(reply.body)
    case .hello(_, let helloOrigin, let hello):
      origin = helloOrigin.rawValue
      sessionHello = trimmed(hello)
    case .frame(_, let routed): frame = trimmed(routed)
    case .ended(_, let id, let endReason):
      sessionID = id.hex
      reason = endReason
    case .ping(_, let ping): flag = ping.rawValue
    }
  }

  func message(zeroFill: Int) throws -> LinkMessage {
    let id = try parsedRequestID(requestID)
    func bytes(_ hex: String?) throws -> Data {
      try hexBytes(try required(hex, "byte field")) + Data(count: zeroFill)
    }
    func reply() throws -> LinkReply {
      LinkReply(status: try required(status, "status"), body: try bytes(body))
    }
    switch kind {
    case "sign_in": return status == nil ? .signIn(try bytes(object)) : .signInAnswer(try reply())
    case "hello":
      let origin = try required(LinkOrigin(rawValue: try required(origin, "origin")), "a known origin")
      return .hello(requestID: id, origin: origin, sessionHello: try bytes(sessionHello))
    case "accept": return .accept(requestID: id, try reply())
    case "frame": return .frame(requestID: id, try bytes(frame))
    case "answer": return .answer(requestID: id, try reply())
    case "ended":
      return .ended(
        requestID: id, sessionID: try hexBytes(try required(sessionID, "session_id")),
        reason: try required(reason, "reason"))
    case "ping":
      return .ping(
        requestID: id, try required(LinkPing(rawValue: try required(flag, "flag")), "a known flag"))
    default: throw VectorError(description: "kind \(kind)")
    }
  }
}

private func required<T>(_ value: T?, _ what: String) throws -> T {
  guard let value else { throw VectorError(description: "no \(what)") }
  return value
}

private func parsedRequestID(_ text: String?) throws -> UInt64 {
  try required(text.flatMap { UInt64($0) }, "request id")
}

/// Lowercase hex only, so each byte string has one spelling.
private func hexBytes(_ text: String) throws -> Data {
  let digits = Array(text.utf8)
  guard digits.count.isMultiple(of: 2) else { throw VectorError(description: "odd hex \(text)") }
  func value(_ digit: UInt8) throws -> UInt8 {
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
    default: throw VectorError(description: "not lowercase hex: \(text)")
    }
  }
  var bytes = Data(capacity: digits.count / 2)
  for index in stride(from: 0, to: digits.count, by: 2) {
    bytes.append(try value(digits[index]) << 4 | value(digits[index + 1]))
  }
  return bytes
}

private func name(of kind: LinkMessageKind) -> String {
  switch kind {
  case .signIn: "sign_in"
  case .hello: "hello"
  case .accept: "accept"
  case .frame: "frame"
  case .answer: "answer"
  case .ended: "ended"
  case .ping: "ping"
  }
}

/// The name of a kind that carries a reply, as sent by the side that sends it: kind 0 from the listener is the sign-in's
/// answer.
private func replyName(of kind: LinkMessageKind) -> String {
  kind == .signIn ? "sign-in-answer" : name(of: kind)
}

private func name(of origin: LinkOrigin) -> String {
  switch origin {
  case .direct: "direct"
  case .relay: "relay"
  }
}

private func name(of ping: LinkPing) -> String {
  switch ping {
  case .ask: "ask"
  case .echo: "echo"
  }
}

private func name(of code: LinkCloseCode) -> String {
  switch code {
  case .normal: "normal"
  case .protocolError: "protocol_error"
  case .textMessage: "text_message"
  case .refused: "refused"
  case .tooLarge: "too_large"
  }
}

// MARK: - Generator

/// A case with the decoder error its refusal must be, which the file does not hold: it names outcomes only.
struct GeneratedLinkFrameCase {
  var vector: LinkFrameVectorCase
  var error: LinkMessageError?
}

enum LinkFrameVectorGenerator {
  static let description =
    "Link messages (docs/spec/link.md, \"Messages\"): u8 kind || u64 request_id || payload, big-endian. Decode each "
    + "case's message, its hex followed by zero_fill zero bytes when present, as sent by sent_by: only a kind 0 "
    + "message reads by its sender, the dialer's being its sign-in and the listener's the sign-in's answer. A "
    + "decoded case gives the message's fields, which encode back to exactly its bytes; the byte field that runs "
    + "to the message's end is followed by the same zero_fill zero bytes, and the request id is a decimal string. "
    + "A closed case closes the link with close_code. A refused case is a hello answered by an accept with "
    + "request_id and status, holding a Problem with reason, the link staying open. The size is checked before "
    + "any of the message is read."

  static func file() -> LinkFrameVectorFile {
    LinkFrameVectorFile(description: description, constants: .engine, cases: cases().map(\.vector))
  }

  /// A session id, a sign-in object and a session hello stand-in, a frame stand-in and a Problem: opaque to the
  /// codec, which checks none of them.
  static let sessionID = Data((0..<16).map { UInt8(0xA0 + $0) })
  static let object = Data("a gateway-sign-in object, as signed".utf8)
  static let sessionHello = Data("a session-hello object, as received".utf8)
  static let routedFrame = Data("a routed session frame, as received".utf8)
  static let problem = Data(#"{"reason":"permission_not_granted"}"#.utf8)
  static let sessionAccept = Data("a session-accept object".utf8)
  static let responseFrame = Data("a response frame".utf8)

  static func header(_ kind: UInt8, _ id: UInt64) -> Data {
    var data = Data([kind])
    withUnsafeBytes(of: id.bigEndian) { data.append(contentsOf: $0) }
    return data
  }

  /// The side that sends an `ended` of `reason`. The listener never seals or opens a routed frame, so the session
  /// spec's end names come from the dialer; the listener alone evicts, resets its clock and loses an answer; either
  /// side may end a session as idle, aged or by its roster, and the vectors give these to both.
  static func sender(of reason: LinkEndReason) -> LinkRole {
    switch reason {
    case .peerClosed, .closed, .frameRejected, .frameLimit, .aged: .dialer
    case .idle, .rosterChanged, .evicted, .clockReset, .answerLost: .listener
    }
  }

  static func cases() -> [GeneratedLinkFrameCase] {
    var cases: [GeneratedLinkFrameCase] = []
    func decoded(
      _ name: String, _ description: String, _ sender: LinkRole, _ message: LinkMessage, zeroFill: Int = 0
    ) {
      // The generator's own messages always encode.
      let bytes = (try? message.encoded()) ?? Data()
      cases.append(
        GeneratedLinkFrameCase(
          vector: LinkFrameVectorCase(
            name: name, description: description, sentBy: senderName(sender),
            message: Data(bytes.dropLast(zeroFill)).hex, zeroFill: zeroFill == 0 ? nil : zeroFill,
            expect: "decoded", decoded: LinkFrameVectorFields(message, zeroFill: zeroFill)),
          error: nil))
    }
    func refused(
      _ name: String, _ description: String, _ sender: LinkRole, _ bytes: Data, _ error: LinkMessageError,
      zeroFill: Int = 0
    ) {
      var vector = LinkFrameVectorCase(
        name: name, description: description, sentBy: senderName(sender), message: bytes.hex,
        zeroFill: zeroFill == 0 ? nil : zeroFill, expect: "closed")
      switch error.outcome {
      case .close(let code): vector.closeCode = code.rawValue
      case .refusedInAccept(let id, let status, let reason):
        vector.expect = "refused"
        vector.requestID = String(id)
        vector.status = status
        vector.reason = reason
      }
      cases.append(GeneratedLinkFrameCase(vector: vector, error: error))
    }
    let largest = UInt64.max
    let frameRoom = LinkMessage.maximumCount - LinkMessage.headerCount

    // Each kind decoded.
    decoded("sign-in", "The dialer's sign-in: kind 0, id 0, then its object.", .dialer, .signIn(object))
    decoded(
      "sign-in-empty",
      "A sign-in with no bytes after the header: framed, and refused by the sign-in's own checks as malformed.",
      .dialer, .signIn(Data()))
    decoded(
      "sign-in-accepted", "The listener's answer to a sign-in that passed: 200 with no body.", .listener,
      .signInAnswer(LinkReply(status: 200, body: Data())))
    decoded(
      "sign-in-refused", "The listener's answer to a refused sign-in: 403 and its Problem.", .listener,
      .signInAnswer(LinkReply(status: 403, body: problem)))
    decoded(
      "hello-direct", "A hello for a session opened on the direct origin.", .listener,
      .hello(requestID: 1, origin: .direct, sessionHello: sessionHello))
    decoded(
      "hello-relay", "A hello for a session opened on the relay origin.", .listener,
      .hello(requestID: 2, origin: .relay, sessionHello: sessionHello))
    decoded(
      "hello-origin-only",
      "A hello holding its origin and nothing more: framed, and refused by the hello's own checks.",
      .listener,
      .hello(requestID: 3, origin: .direct, sessionHello: Data()))
    decoded(
      "accept", "An accept of hello 1: 200 and the session-accept.", .dialer,
      .accept(requestID: 1, LinkReply(status: 200, body: sessionAccept)))
    decoded(
      "accept-refused", "An accept of hello 2 refusing it: 403 and a Problem.", .dialer,
      .accept(requestID: 2, LinkReply(status: 403, body: problem)))
    decoded("frame", "A routed frame.", .listener, .frame(requestID: 4, routedFrame))
    decoded(
      "frame-empty",
      "A frame with no bytes after the header: framed, and answered by the session's own checks.",
      .listener, .frame(requestID: 5, Data()))
    decoded(
      "answer", "An answer to frame 4: 200 and the response frame.", .dialer,
      .answer(requestID: 4, LinkReply(status: 200, body: responseFrame)))
    decoded(
      "answer-no-content", "An answer to a finish or a close: 204 with no body.", .dialer,
      .answer(requestID: 5, LinkReply(status: 204, body: Data())))
    let highest = LinkReply.statusRange.upperBound
    decoded(
      "sign-in-answer-status-599",
      "A sign-in's answer of 599, the highest status a reply carries, and a Problem.",
      .listener, .signInAnswer(LinkReply(status: highest, body: problem)))
    decoded(
      "accept-status-599", "An accept of 599, the highest status a reply carries, and a Problem.", .dialer,
      .accept(requestID: 1, LinkReply(status: highest, body: problem)))
    decoded(
      "answer-status-599", "An answer of 599, the highest status a reply carries, and a Problem.", .dialer,
      .answer(requestID: 4, LinkReply(status: highest, body: problem)))
    for (index, reason) in LinkEndReason.allCases.enumerated() {
      decoded(
        "ended-\(reason.rawValue.replacingOccurrences(of: "_", with: "-"))",
        "An ended for the session hello \(index + 1) opened, with the reason \(reason.rawValue).",
        sender(of: reason),
        .ended(requestID: UInt64(index + 1), sessionID: sessionID, reason: reason.rawValue))
    }
    decoded(
      "ended-unknown-reason", "An ended with a reason this party does not know: kept, never refused.",
      .dialer,
      .ended(requestID: 1, sessionID: sessionID, reason: "a_later_reason"))
    decoded(
      "ended-longest-reason", "An ended whose reason is a 255-byte token.", .listener,
      .ended(requestID: 1, sessionID: sessionID, reason: String(repeating: "z", count: 255)))
    decoded("ping-ask", "A ping asking.", .listener, .ping(requestID: 1, .ask))
    decoded("ping-echo", "The echo of the dialer's ping 1.", .listener, .ping(requestID: 1, .echo))
    decoded(
      "largest-request-id", "A ping with the largest request id, 2^64 - 1.", .dialer,
      .ping(requestID: largest, .ask))
    decoded(
      "largest-message", "A frame filling the largest message, 9 + 4 MiB + 64 KiB bytes.", .listener,
      .frame(requestID: 6, Data(count: frameRoom)), zeroFill: frameRoom)

    // The size, then the header.
    refused(
      "over-largest-message", "A frame one byte over the largest message.", .listener, header(3, 6),
      .tooLarge, zeroFill: frameRoom + 1)
    refused(
      "over-largest-unknown-kind",
      "Kind 7, one byte over the largest message: the size is checked before the kind.", .listener,
      header(7, 6), .tooLarge, zeroFill: frameRoom + 1)
    refused("empty", "No bytes at all.", .listener, Data(), .shortHeader)
    refused(
      "short-header", "The first 8 bytes of a ping's header.", .dialer, header(6, 1).prefix(8), .shortHeader)
    refused("unknown-kind-7", "Kind 7.", .listener, header(7, 1) + Data([0]), .unknownKind)
    refused("unknown-kind-255", "Kind 255.", .dialer, header(255, 1), .unknownKind)
    refused(
      "sign-in-nonzero-id", "A sign-in with request id 1.", .dialer, header(0, 1) + object, .signInRequestID)
    refused(
      "sign-in-answer-nonzero-id", "A sign-in's answer with request id 1.", .listener,
      header(0, 1) + Data([0, 200]), .signInRequestID)
    // Each with a payload its kind takes, so that only the id is wrong.
    let payloads: [(LinkMessageKind, LinkRole, Data)] = [
      (.hello, .listener, Data([1]) + sessionHello), (.accept, .dialer, Data([0, 200]) + sessionAccept),
      (.frame, .listener, routedFrame), (.answer, .dialer, Data([0, 204])),
      (.ended, .listener, sessionID + Data([4]) + Data("idle".utf8)), (.ping, .dialer, Data([0])),
    ]
    for (kind, sender, payload) in payloads {
      refused(
        "\(name(of: kind))-zero-id",
        "A \(name(of: kind)) message, kind \(kind.rawValue), with request id 0, which only kind 0 has.",
        sender, header(kind.rawValue, 0) + payload, .zeroRequestID)
    }

    // Payloads that do not fit their kind.
    refused(
      "sign-in-answer-empty", "A sign-in's answer with no status.", .listener, header(0, 0), .payloadLength)
    refused(
      "sign-in-answer-short", "A sign-in's answer with one byte of its status.", .listener,
      header(0, 0) + Data([0]), .payloadLength)
    refused(
      "sign-in-accepted-with-body",
      "A sign-in's answer of 200 with a body: one that passes is answered with none.", .listener,
      header(0, 0) + Data([0, 200]) + Data("{}".utf8), .passedSignInWithBody)
    refused("hello-empty", "A hello with no origin byte.", .listener, header(1, 1), .payloadLength)
    refused("accept-empty", "An accept with no status.", .dialer, header(2, 1), .payloadLength)
    refused(
      "answer-short", "An answer with one byte of its status.", .dialer, header(4, 1) + Data([0]),
      .payloadLength)
    // A reply's status, outside 200 to 599: no HTTP status below 200 is a final answer.
    let replies: [(LinkMessageKind, String, LinkRole, UInt64)] = [
      (.signIn, "A sign-in's answer", .listener, 0), (.accept, "An accept", .dialer, 1),
      (.answer, "An answer", .dialer, 4),
    ]
    for (kind, prose, sender, id) in replies {
      for status: UInt16 in [0, 199, 600] {
        refused(
          "\(replyName(of: kind))-status-\(status)", "\(prose) of status \(status), outside 200 to 599.",
          sender, header(kind.rawValue, id) + Data([UInt8(status >> 8), UInt8(status & 0xFF)]) + problem,
          .statusOutOfRange)
      }
    }
    refused("ended-empty", "An ended with no payload.", .dialer, header(5, 1), .payloadLength)
    refused(
      "ended-short-session-id", "An ended with 15 bytes of a session id.", .dialer,
      header(5, 1) + sessionID.prefix(15), .payloadLength)
    refused(
      "ended-no-reason", "An ended with its session id and no reason length.", .dialer,
      header(5, 1) + sessionID, .payloadLength)
    refused("ping-empty", "A ping with no flag.", .listener, header(6, 1), .payloadLength)
    refused("ping-two-bytes", "A ping of two bytes.", .listener, header(6, 1) + Data([0, 0]), .payloadLength)
    refused("ping-flag-2", "A ping whose flag is 2.", .dialer, header(6, 1) + Data([2]), .unknownPingFlag)
    refused(
      "ping-flag-255", "A ping whose flag is 255.", .dialer, header(6, 1) + Data([255]), .unknownPingFlag)

    // An ended's reason.
    let ended = header(5, 1) + sessionID
    refused(
      "ended-truncated-reason", "A reason of length 5 with 4 bytes.", .listener,
      ended + Data([5]) + Data("idle".utf8), .truncatedReason)
    refused(
      "ended-empty-reason", "A reason of length 0, which is no token.", .listener, ended + Data([0]),
      .invalidReason)
    refused(
      "ended-reason-with-space", "The reason \"peer closed\", with a space.", .dialer,
      ended + Data([11]) + Data("peer closed".utf8), .invalidReason)
    refused(
      "ended-reason-with-delete", "A reason holding the byte 0x7f.", .dialer, ended + Data([2, 0x61, 0x7F]),
      .invalidReason)
    refused(
      "ended-reason-not-ascii", "A reason holding the UTF-8 of an e with an acute accent.", .dialer,
      ended + Data([2, 0xC3, 0xA9]), .invalidReason)
    refused(
      "ended-trailing-byte", "An ended with a byte after its reason.", .listener,
      ended + Data([4]) + Data("idle".utf8) + Data([0]), .trailingBytes)

    // A hello's origin, refused in its accept.
    for origin: UInt8 in [0, 3, 255] {
      refused(
        "hello-origin-\(origin)", "A hello whose origin is \(origin): refused in its accept, with 400.",
        .listener, header(1, 7) + Data([origin]) + sessionHello, .unknownOrigin(requestID: 7))
    }
    refused(
      "hello-origin-3-only", "A hello holding origin 3 and nothing more: refused in its accept.", .listener,
      header(1, 8) + Data([3]), .unknownOrigin(requestID: 8))
    return cases
  }

  private static func senderName(_ role: LinkRole) -> String {
    switch role {
    case .listener: "listener"
    case .dialer: "dialer"
    }
  }
}

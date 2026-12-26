import CerebryteProtocol
import Crypto
import Foundation
import Synchronization

/// How a session ended. Raw values are stable and suitable as log and metric labels.
public enum SessionEnd: String, Equatable, Sendable, CaseIterable {
  /// The peer sent `close`.
  case peerClosed = "peer_closed"
  /// This side sent `close`.
  case closed = "closed"
  /// A frame opened and then broke the rules of its padding or its message (``FrameRejection``).
  case frameRejected = "frame_rejected"
  /// 2^32 frames were sealed or opened in one direction.
  case frameLimit = "frame_limit"
}

/// Why a frame could not be sealed or opened.
public enum SessionFrameError: Error, Equatable, Sendable {
  /// The frame was refused. One refused before it opened changed nothing; one that opened and then broke the rules
  /// ended the session (``SessionEnd/frameRejected``, ``FrameRejection/followsOpening``).
  case rejected(FrameRejection)
  /// The session has ended; nothing more is sealed or opened.
  case ended(SessionEnd)
  /// Not this side's turn: a request is in flight, or no request is waiting for its response. Nothing changed.
  case outOfTurn
  /// The message does not fit a frame. Nothing changed.
  case messageTooLarge
  /// The message breaks a rule of its encoding (docs/spec/session.md, "Messages"). Nothing changed.
  case invalidMessage
}

/// What an initiator's open frame held.
public enum InitiatorEvent: Equatable, Sendable {
  case response(SessionResponse)
  /// The responder closed the session.
  case closed
}

/// What a responder's open frame held.
public enum ResponderEvent: Equatable, Sendable {
  case request(SessionRequest)
  /// The initiator closed the session.
  case closed
}

/// One session's two contexts and counters, and whose turn it is (docs/spec/session.md, "Frames"). A frame refused
/// before it opens changes nothing, for anyone who has seen the session id can send one: HPKE's sequence number moves
/// only when a frame opens, so the context stays in step with ``received``. A frame that opens can be only the peer's,
/// and one that then breaks the rules ends the session, as both counters have moved past it.
struct SessionChannel: Sendable {
  /// Frames each direction carries at most.
  static let frameLimit: UInt64 = 1 << 32

  let sessionID: SessionID
  var sender: HPKE.Sender
  var recipient: HPKE.Recipient
  /// The counter of the next frame sealed.
  var sent: UInt64
  /// The counter of the next frame opened.
  var received: UInt64
  /// True while a request waits for its response.
  var exchanging = false
  var end: SessionEnd?

  mutating func seal(_ type: FrameType, _ payload: Data) throws(SessionFrameError) -> Data {
    if let end { throw .ended(end) }
    guard Frame.fits(payload.count) else { throw .messageTooLarge }
    guard sent < Self.frameLimit else { throw ended(.frameLimit) }
    let header = FrameHeader(type: type, sessionID: sessionID, counter: UInt32(sent))
    do {
      let frame = try Frame.seal(payload, header: header, with: &sender)
      sent += 1
      return frame
    } catch {
      throw ended(.closed)
    }
  }

  /// The payload of the next frame, which must be of one of `types`.
  mutating func open(
    _ data: Data, expecting types: Set<FrameType>
  ) throws(SessionFrameError) -> (type: FrameType, payload: Data) {
    if let end { throw .ended(end) }
    guard received < Self.frameLimit else { throw ended(.frameLimit) }
    let frame: Frame
    let plaintext: Data
    do throws(FrameRejection) {
      frame = try Frame(parsing: data)
      guard frame.header.sessionID == sessionID else { throw .wrongSession }
      guard types.contains(frame.header.type) else { throw .unexpectedType }
      guard UInt64(frame.header.counter) == received else { throw .counterOutOfOrder }
      plaintext = try frame.unseal(with: &recipient)
    } catch {
      throw .rejected(error)
    }
    received += 1
    do throws(FrameRejection) {
      let payload = try Frame.unpadded(plaintext)
      if frame.header.type == .close {
        guard payload.isEmpty else { throw .invalidMessage }
        end = .peerClosed
      }
      return (frame.header.type, payload)
    } catch {
      throw reject(error)
    }
  }

  /// Ends the session and refuses a frame that opened.
  mutating func reject(_ rejection: FrameRejection) -> SessionFrameError {
    end = .frameRejected
    return .rejected(rejection)
  }

  /// A `close` frame, or nil when the session had already ended or no frame is left to seal it in.
  mutating func close() -> Data? {
    guard end == nil else { return nil }
    let frame = try? seal(.close, Data())
    end = end ?? .closed
    return frame
  }

  private mutating func ended(_ reason: SessionEnd) -> SessionFrameError {
    end = reason
    return .ended(reason)
  }
}

/// The initiator's open session: it seals one request at a time and opens each response.
public final class InitiatorSession: Sendable {
  public let sessionID: SessionID
  /// The responder's roster id.
  public let responder: String
  /// The responder's clock minus the initiator's, as the handshake showed it, in whole seconds: the midpoint of
  /// what the accept's time and the handshake's span allow (docs/spec/time.md, "Sessions").
  public let clockOffset: Int64
  /// How far either way the offset may be from ``clockOffset``, in whole seconds, rounded up: at least 1, for the
  /// accept's time is a whole second.
  public let clockOffsetBound: Int64
  /// The session's maximum age the accept stated, in seconds, from 1 to 86,400; nil when it stated none. Advisory:
  /// the responder ends the session at its own maximum age whatever the initiator does.
  public let maximumAgeSeconds: Int64?
  let channel: Mutex<SessionChannel>

  init(
    channel: SessionChannel, responder: String, clockOffset: Int64, clockOffsetBound: Int64,
    maximumAgeSeconds: Int64?
  ) {
    sessionID = channel.sessionID
    self.responder = responder
    self.clockOffset = clockOffset
    self.clockOffsetBound = clockOffsetBound
    self.maximumAgeSeconds = maximumAgeSeconds
    self.channel = Mutex(channel)
  }

  /// Nil while the session is open.
  public var end: SessionEnd? { channel.withLock { $0.end } }

  /// The `request` frame for `request`. Only when no request is in flight.
  public func seal(_ request: SessionRequest) throws(SessionFrameError) -> Data {
    guard let payload = request.encoded else { throw .invalidMessage }
    return try channel.withLock { (channel: inout SessionChannel) throws(SessionFrameError) -> Data in
      if let end = channel.end { throw .ended(end) }
      guard !channel.exchanging else { throw .outOfTurn }
      let frame = try channel.seal(.request, payload)
      channel.exchanging = true
      return frame
    }
  }

  /// Opens the responder's frame: the response to the request in flight, or `close`.
  public func open(_ frame: Data) throws(SessionFrameError) -> InitiatorEvent {
    try channel.withLock { (channel: inout SessionChannel) throws(SessionFrameError) -> InitiatorEvent in
      let types: Set<FrameType> = channel.exchanging ? [.response, .close] : [.close]
      let (type, payload) = try channel.open(frame, expecting: types)
      guard type == .response else { return .closed }
      guard let response = SessionResponse(parsing: payload) else { throw channel.reject(.invalidMessage) }
      channel.exchanging = false
      return .response(response)
    }
  }

  /// Ends the session: the `close` frame to send, or nil when it had already ended.
  public func close() -> Data? { channel.withLock { $0.close() } }
}

/// The responder's open session: it opens one request at a time and seals its response.
public final class ResponderSession: Sendable {
  public let sessionID: SessionID
  /// The initiator's roster id: the subject of every request the session carries.
  public let initiator: String
  let channel: Mutex<SessionChannel>

  init(channel: SessionChannel, initiator: String) {
    sessionID = channel.sessionID
    self.initiator = initiator
    self.channel = Mutex(channel)
  }

  /// Nil while the session is open.
  public var end: SessionEnd? { channel.withLock { $0.end } }

  /// Opens the initiator's frame: a request when none is waiting for its response, or `close`.
  public func open(_ frame: Data) throws(SessionFrameError) -> ResponderEvent {
    try channel.withLock { (channel: inout SessionChannel) throws(SessionFrameError) -> ResponderEvent in
      let types: Set<FrameType> = channel.exchanging ? [.close] : [.request, .close]
      let (type, payload) = try channel.open(frame, expecting: types)
      guard type == .request else { return .closed }
      guard let request = SessionRequest(parsing: payload) else { throw channel.reject(.invalidMessage) }
      channel.exchanging = true
      return .request(request)
    }
  }

  /// The `response` frame for the request waiting.
  public func seal(_ response: SessionResponse) throws(SessionFrameError) -> Data {
    guard let payload = response.encoded else { throw .invalidMessage }
    return try channel.withLock { (channel: inout SessionChannel) throws(SessionFrameError) -> Data in
      if let end = channel.end { throw .ended(end) }
      guard channel.exchanging else { throw .outOfTurn }
      let frame = try channel.seal(.response, payload)
      channel.exchanging = false
      return frame
    }
  }

  /// Ends the session: the `close` frame to send, or nil when it had already ended.
  public func close() -> Data? { channel.withLock { $0.close() } }
}

// Keeps the contexts' keys out of logs, string interpolation and dump().
extension InitiatorSession: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "InitiatorSession(\(sessionID))" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

extension ResponderSession: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "ResponderSession(\(sessionID))" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}

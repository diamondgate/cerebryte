import CerebryteProtocol
import Crypto
import Foundation

/// Why a frame was refused, in the order the checks run (docs/spec/session.md, "Frames"). A refusal before the frame
/// opens changes nothing; one after it opened ends the session (``followsOpening``). Raw values are stable and
/// suitable as metric labels.
public enum FrameRejection: String, Error, Equatable, Sendable, CaseIterable {
  /// The frame does not parse exactly: version, type, lengths, a ciphertext of whole buckets, no trailing bytes.
  case malformed = "malformed_frame"
  /// The frame names another session.
  case wrongSession = "wrong_session"
  /// A frame of a type this side does not take now.
  case unexpectedType = "unexpected_frame_type"
  /// The counter is not the next one in its direction.
  case counterOutOfOrder = "counter_out_of_order"
  /// The ciphertext did not open under the direction's context and the header.
  case unsealFailed = "frame_unseal_failed"
  /// The plaintext's length or padding is wrong.
  case invalidPadding = "invalid_padding"
  /// The plaintext is not a message of the frame's type.
  case invalidMessage = "invalid_message"

  /// Whether the frame had opened, so only the peer can have sealed it: a refusal for this reason ends an open session.
  public var followsOpening: Bool {
    switch self {
    case .malformed, .wrongSession, .unexpectedType, .counterOutOfOrder, .unsealFailed: false
    case .invalidPadding, .invalidMessage: true
    }
  }

  /// The one reason a responder answers every frame refused before it opened with: anyone who has seen a session id
  /// can send one, and the check it failed would show the session's state, such as whether a request is in flight.
  /// Only the answer's body and status hide the check: a frame that reaches the AEAD takes longer to refuse than one
  /// that stops at its header, so timing can still show it, and the counter is in the cleartext header for anyone
  /// on the frame's path.
  public static let refusedBeforeOpening = "frame_refused"

  /// The reason a responder answers a frame refused for this with: ``refusedBeforeOpening`` before the frame opened,
  /// its own reason after, as only the peer can seal a frame that opens.
  public var answered: String { followsOpening ? rawValue : Self.refusedBeforeOpening }
}

/// A frame's type, the byte after its version.
public enum FrameType: UInt8, Sendable {
  case finish = 1
  case request = 2
  case response = 3
  case close = 4
}

/// The bytes bound as associated data: `u16 version || u8 type || session id || u32 counter`.
struct FrameHeader: Equatable, Sendable {
  static let version: UInt16 = 1
  static let count = 23

  var type: FrameType
  var sessionID: SessionID
  var counter: UInt32

  var encoded: Data {
    var writer = ByteWriter()
    writer.append(Self.version)
    writer.append(type.rawValue)
    writer.append(sessionID.bytes)
    writer.append(counter)
    return writer.bytes
  }
}

/// One frame: its header, the encapsulation a `finish` carries, and the sealed, padded plaintext.
public struct Frame: Sendable {
  /// The padded plaintext is at most 4 MiB.
  public static let maximumPlaintextCount = 4 << 20
  /// The header's length: what a transport reads to learn the frame's session (``sessionID(of:)``) before the rest.
  public static let headerCount = FrameHeader.count
  /// The most bytes any frame takes: a `finish` holding the largest plaintext. A transport can refuse a longer
  /// frame before reading it all.
  public static let maximumCount =
    FrameHeader.count + 4 + SealedBox.encapsulationCount + 4 + maximumPlaintextCount + SealedBox.tagCount

  let header: FrameHeader
  /// The header exactly as received: what the ciphertext is bound to.
  let encodedHeader: Data
  /// Present on a `finish` alone: the HPKE encapsulation to Kr.
  let encapsulation: Data?
  let ciphertext: Data

  init(parsing data: Data) throws(FrameRejection) {
    var reader = ByteReader(data)
    guard reader.read(UInt16.self) == FrameHeader.version,
      let type = reader.read(UInt8.self).flatMap(FrameType.init(rawValue:)),
      let sessionID = reader.read(count: SessionID.count).flatMap(SessionID.init(bytes:)),
      let counter = reader.read(UInt32.self)
    else { throw .malformed }
    let encodedHeader = Data(data.prefix(reader.consumedCount))
    var encapsulation: Data?
    if type == .finish {
      guard let read = reader.readLong(), read.count == SealedBox.encapsulationCount else { throw .malformed }
      encapsulation = read
    }
    guard let ciphertext = reader.readLong(), reader.isAtEnd, Self.isCiphertextCount(ciphertext.count) else {
      throw .malformed
    }
    header = FrameHeader(type: type, sessionID: sessionID, counter: counter)
    self.encodedHeader = encodedHeader
    self.encapsulation = encapsulation
    self.ciphertext = ciphertext
  }

  /// The session a frame's header names, read without opening the frame; nil when the header does not parse. A
  /// responder finds the session a frame is for by it, and that session checks the whole frame as usual.
  public static func sessionID(of data: Data) -> SessionID? {
    var reader = ByteReader(data)
    guard reader.read(UInt16.self) == FrameHeader.version,
      reader.read(UInt8.self).flatMap(FrameType.init(rawValue:)) != nil
    else { return nil }
    return reader.read(count: SessionID.count).flatMap(SessionID.init(bytes:))
  }

  /// The cleartext header a frame starts with, read without opening the frame: its type, the session it names and its
  /// counter; nil when the header does not parse. A party that carries frames it cannot open, as the coordinator does a
  /// routed session's, reads by it where each frame belongs and where it comes in its direction. Nothing in it is
  /// authenticated until the frame opens under the header.
  public static func header(of data: Data) -> (type: FrameType, sessionID: SessionID, counter: UInt32)? {
    var reader = ByteReader(data)
    guard reader.read(UInt16.self) == FrameHeader.version,
      let type = reader.read(UInt8.self).flatMap(FrameType.init(rawValue:)),
      let sessionID = reader.read(count: SessionID.count).flatMap(SessionID.init(bytes:)),
      let counter = reader.read(UInt32.self)
    else { return nil }
    return (type, sessionID, counter)
  }

  /// A padded plaintext of at least one bucket and at most the maximum, and the tag.
  private static func isCiphertextCount(_ count: Int) -> Bool {
    let plaintext = count - SealedBox.tagCount
    return plaintext >= SealedBox.bucketCount && plaintext % SealedBox.bucketCount == 0
      && plaintext <= maximumPlaintextCount
  }

  /// Whether a payload of `count` bytes fits a frame once padded.
  static func fits(_ count: Int) -> Bool {
    SealedBox.paddedCount(forPayloadCount: count).map { $0 <= maximumPlaintextCount } ?? false
  }

  /// Pads `payload` and seals it under `header` as associated data. The caller has checked it ``fits(_:)``.
  static func seal(
    _ payload: Data, header: FrameHeader, encapsulation: Data? = nil, with sender: inout HPKE.Sender
  ) throws -> Data {
    guard let plaintext = SealedBox.padded(payload) else { throw FrameRejection.malformed }
    let encodedHeader = header.encoded
    let ciphertext = try sender.seal(plaintext, authenticating: encodedHeader)
    var writer = ByteWriter()
    writer.append(encodedHeader)
    if let encapsulation { writer.appendLong(encapsulation) }
    writer.appendLong(ciphertext)
    return writer.bytes
  }

  /// The payload: the ciphertext opened under the header as received, then unpadded.
  func open(with recipient: inout HPKE.Recipient) throws(FrameRejection) -> Data {
    try Self.unpadded(try unseal(with: &recipient))
  }

  /// The padded plaintext: the ciphertext opened under the header as received. A ciphertext that does not open leaves
  /// `recipient` as it was.
  func unseal(with recipient: inout HPKE.Recipient) throws(FrameRejection) -> Data {
    do {
      return try recipient.open(ciphertext, authenticating: encodedHeader)
    } catch {
      throw .unsealFailed
    }
  }

  static func unpadded(_ plaintext: Data) throws(FrameRejection) -> Data {
    do {
      return try SealedBox.unpadded(plaintext)
    } catch {
      throw .invalidPadding
    }
  }
}

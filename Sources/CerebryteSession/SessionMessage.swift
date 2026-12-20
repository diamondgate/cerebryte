import CerebryteProtocol
import Foundation

/// One API request as a `request` frame carries it (docs/spec/session.md, "Messages").
public struct SessionRequest: Equatable, Sendable {
  /// 1 to 16 uppercase ASCII letters.
  public var method: String
  /// The path with its query: starts with `/`, printable ASCII without spaces.
  public var path: String
  /// Nil when there is no body; otherwise printable ASCII, spaces allowed, at most 255 bytes.
  public var contentType: String?
  /// Empty when ``contentType`` is nil.
  public var body: Data

  public init(method: String, path: String, contentType: String? = nil, body: Data = Data()) {
    self.method = method
    self.path = path
    self.contentType = contentType
    self.body = body
  }

  /// `short(Method) || long(Path) || short(ContentType) || long(Body)`; nil when a field breaks its rule.
  var encoded: Data? {
    let methodBytes = Data(method.utf8)
    let pathBytes = Data(path.utf8)
    guard Self.isMethod(methodBytes), Self.isPath(pathBytes),
      let contentTypeBytes = encodedContentType(contentType, body: body)
    else { return nil }
    var writer = ByteWriter()
    writer.appendShort(methodBytes)
    writer.appendLong(pathBytes)
    writer.appendShort(contentTypeBytes)
    writer.appendLong(body)
    return writer.bytes
  }

  init?(parsing data: Data) {
    var reader = ByteReader(data)
    guard let method = reader.readShort(), Self.isMethod(method), let path = reader.readLong(),
      Self.isPath(path),
      let contentType = reader.readShort(), let body = reader.readLong(), reader.isAtEnd,
      isContentTypeField(contentType, body: body)
    else { return nil }
    self.init(
      method: String(decoding: method, as: UTF8.self), path: String(decoding: path, as: UTF8.self),
      contentType: decodedContentType(contentType), body: body)
  }

  private static func isMethod(_ bytes: Data) -> Bool {
    (1...16).contains(bytes.count) && bytes.allSatisfy { (0x41...0x5A).contains($0) }
  }

  private static func isPath(_ bytes: Data) -> Bool {
    bytes.first == UInt8(ascii: "/") && bytes.allSatisfy { (0x21...0x7E).contains($0) }
  }
}

/// One API response as a `response` frame carries it (docs/spec/session.md, "Messages").
public struct SessionResponse: Equatable, Sendable {
  /// 100 to 599.
  public var status: Int
  /// As a request's.
  public var contentType: String?
  /// Empty when ``contentType`` is nil.
  public var body: Data

  public init(status: Int, contentType: String? = nil, body: Data = Data()) {
    self.status = status
    self.contentType = contentType
    self.body = body
  }

  /// `u16 Status || short(ContentType) || long(Body)`; nil when a field breaks its rule.
  var encoded: Data? {
    guard Self.statuses.contains(status), let contentTypeBytes = encodedContentType(contentType, body: body)
    else { return nil }
    var writer = ByteWriter()
    writer.append(UInt16(status))
    writer.appendShort(contentTypeBytes)
    writer.appendLong(body)
    return writer.bytes
  }

  init?(parsing data: Data) {
    var reader = ByteReader(data)
    guard let status = reader.read(UInt16.self), Self.statuses.contains(Int(status)),
      let contentType = reader.readShort(), let body = reader.readLong(), reader.isAtEnd,
      isContentTypeField(contentType, body: body)
    else { return nil }
    self.init(status: Int(status), contentType: decodedContentType(contentType), body: body)
  }

  private static let statuses = 100...599
}

/// The content type's bytes, empty for none; nil when it is not printable ASCII of 1 to 255 bytes, or when there
/// is a body without one.
private func encodedContentType(_ contentType: String?, body: Data) -> Data? {
  guard let contentType else { return body.isEmpty ? Data() : nil }
  let bytes = Data(contentType.utf8)
  return isContentType(bytes) ? bytes : nil
}

/// Whether an encoded content type is empty with an empty body, or a content type.
private func isContentTypeField(_ bytes: Data, body: Data) -> Bool {
  bytes.isEmpty ? body.isEmpty : isContentType(bytes)
}

/// Nil for the empty field.
private func decodedContentType(_ bytes: Data) -> String? {
  bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
}

private func isContentType(_ bytes: Data) -> Bool {
  (1...255).contains(bytes.count) && bytes.allSatisfy { (0x20...0x7E).contains($0) }
}

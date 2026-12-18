import Foundation

extension UUID {
  /// The 16 bytes in RFC 9562 order, as ids are framed.
  var enrollmentBytes: Data { withUnsafeBytes(of: uuid) { Data($0) } }

  /// From the first 16 bytes; callers pass exactly 16 (a fixed-length read or a hash prefix).
  init(enrollmentBytes bytes: Data) {
    var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    withUnsafeMutableBytes(of: &uuid) { $0.copyBytes(from: bytes.prefix(16)) }
    self.init(uuid: uuid)
  }
}

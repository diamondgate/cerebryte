import Foundation

/// Reading the client's settings files, whose contents are untrusted: only regular files, and only so much.
enum ConfigFile {
  static let sizeLimit = 1 << 16
  static let tooLong = "longer than \(sizeLimit) bytes"

  /// The attributes of what is at `path`, a symbolic link's own included; nil when nothing is there.
  static func attributes(at path: String) throws -> [FileAttributeKey: Any]? {
    do {
      return try FileManager.default.attributesOfItem(atPath: path)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return nil
    }
  }

  static func isRegularFile(_ attributes: [FileAttributeKey: Any]) -> Bool {
    attributes[.type] as? FileAttributeType == .typeRegular
  }

  /// The file's bytes; nil when there are more than `sizeLimit`.
  static func contents(at path: String) throws -> Data? {
    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? file.close() }
    let data = try file.read(upToCount: sizeLimit + 1) ?? Data()
    return data.count <= sizeLimit ? data : nil
  }
}

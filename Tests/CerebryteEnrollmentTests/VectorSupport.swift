import CerebryteProtocol
import Foundation

// Vectors live in spec/vectors/ for other implementations. Signing and sealing are randomized, so vectors are checked
// by verifying and opening, never by producing them again. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write
// A file whose cases are unchanged and still pass is left as it is.

let writesVectors = ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1"

struct VectorError: Error, CustomStringConvertible {
  let description: String
}

/// A vector file: settings, objects by name, and cases.
protocol EnrollmentVectorDocument: Codable {
  /// The same file without keys, objects or results that change each time it is generated: what changes when the
  /// cases do.
  var manifest: Self { get }
  /// One line per case whose result differs from the file; empty when all match.
  func mismatches() throws -> [String]
}

extension EnrollmentVectorDocument {
  static func load(_ name: String) throws -> Self {
    try JSONDecoder().decode(Self.self, from: Data(contentsOf: vectorURL(name)))
  }

  /// Writes `self` unless the file at `name` has the same manifest and still passes.
  func write(to name: String) throws {
    if let existing = try? Self.load(name),
      try vectorEncoder.encode(existing.manifest) == vectorEncoder.encode(manifest),
      try existing.mismatches().isEmpty
    {
      return
    }
    try (vectorEncoder.encode(self) + Data("\n".utf8)).write(to: vectorURL(name))
  }
}

func vectorURL(_ name: String) -> URL {
  URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/\(name)")
}

private let vectorEncoder: JSONEncoder = {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  return encoder
}()

func decodeBase64(_ value: String, _ what: String) throws -> Data {
  guard let data = Data(base64Encoded: value) else { throw VectorError(description: "\(what) is not base64") }
  return data
}

func decodeHex(_ value: String, _ what: String) throws -> Data {
  let bytes = Array(value.utf8)
  guard bytes.count % 2 == 0 else { throw VectorError(description: "\(what) is not hex") }
  var data = Data()
  for index in stride(from: 0, to: bytes.count, by: 2) {
    guard let byte = UInt8(String(decoding: bytes[index..<index + 2], as: UTF8.self), radix: 16) else {
      throw VectorError(description: "\(what) is not hex")
    }
    data.append(byte)
  }
  return data
}

extension Data {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// A wall clock fixed at one second.
struct FixedClock: VerifyingClock, SigningClock {
  let seconds: Int64

  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}

/// Stands for an id a manifest leaves out.
let nullUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

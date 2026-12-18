import Foundation

/// Appends big-endian integers and length-prefixed fields (docs/spec/signed-object.md, "Encodings").
struct ByteWriter {
  private(set) var bytes = Data()

  mutating func append<T: FixedWidthInteger>(_ value: T) {
    withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
  }

  mutating func append(_ data: some DataProtocol) { bytes.append(contentsOf: data) }

  /// u8 length, then the bytes; the caller has checked the length fits.
  mutating func appendShort(_ data: some DataProtocol) {
    append(UInt8(data.count))
    append(data)
  }

  /// u32 length, then the bytes.
  mutating func appendLong(_ data: some DataProtocol) {
    append(UInt32(data.count))
    append(data)
  }
}

/// Reads what ``ByteWriter`` writes. Every read returns nil if the input runs out, never traps.
struct ByteReader {
  private let bytes: Data
  private var offset: Int

  init(_ bytes: Data) {
    self.bytes = Data(bytes)
    offset = 0
  }

  var isAtEnd: Bool { offset == bytes.count }

  /// How many bytes the reads so far consumed.
  var consumedCount: Int { offset }

  mutating func read<T: FixedWidthInteger>(_: T.Type) -> T? {
    guard let field = read(count: MemoryLayout<T>.size) else { return nil }
    return field.reduce(T.zero) { ($0 << 8) | T($1) }
  }

  mutating func read(count: Int) -> Data? {
    guard count >= 0, bytes.count - offset >= count else { return nil }
    defer { offset += count }
    return bytes.subdata(in: offset..<offset + count)
  }

  mutating func readShort() -> Data? {
    guard let count = read(UInt8.self) else { return nil }
    return read(count: Int(count))
  }

  mutating func readLong() -> Data? {
    guard let count = read(UInt32.self) else { return nil }
    return read(count: Int(count))
  }
}

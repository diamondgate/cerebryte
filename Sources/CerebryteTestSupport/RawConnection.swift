import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Connections the listener had not closed within the tests' bound.
public struct StillOpen: Error {
  public init() {}
}

/// Bytes the listener had not taken within the tests' bound.
public struct Unsent: Error {}

#if canImport(Glibc)
  private let streamSocket = Int32(SOCK_STREAM.rawValue)
  private let noSignal = Int32(MSG_NOSIGNAL)
#else
  private let streamSocket = SOCK_STREAM
  private let noSignal: Int32 = 0
#endif

/// A connection to a loopback listener that sends exactly the bytes it is given, when it is given them, and reads
/// only when it is told to, as no HTTP client would: a request trickled a byte at a time, one left unfinished, or
/// answers left unread. Used by one task at a time.
public final class RawConnection: Sendable {
  /// What a connection received, and how it stands: open, closed by the listener in order, or reset.
  public struct Received: Sendable {
    public enum Ending: Equatable, Sendable { case open, closed, reset }

    public var bytes: [UInt8]
    public var ending: Ending
  }

  private let descriptor: Int32

  /// - Parameters:
  ///   - receiveBufferBytes: the socket's receive buffer, set before it connects, so the window it offers stays that
  ///     small: what the listener can send before the test reads is then bounded by its own buffers.
  public init(port: Int, receiveBufferBytes: Int32? = nil) throws {
    descriptor = try Self.connected(to: port, receiveBufferBytes: receiveBufferBytes)
  }

  deinit { close(descriptor) }

  /// A nonblocking socket connected to `port` on 127.0.0.1.
  private static func connected(to port: Int, receiveBufferBytes: Int32?) throws -> Int32 {
    let descriptor = socket(AF_INET, streamSocket, 0)
    guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    #if canImport(Darwin)
      var on: Int32 = 1
      setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    #endif
    if var bytes = receiveBufferBytes {
      setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &bytes, socklen_t(MemoryLayout<Int32>.size))
    }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port).bigEndian)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0, fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else {
      let code = errno
      close(descriptor)
      throw POSIXError(.init(rawValue: code) ?? .EIO)
    }
    return descriptor
  }

  /// Sends all of `text` as the socket takes it; false once the listener has closed the connection.
  public func write(_ text: String) async throws -> Bool { try await write(Array(text.utf8)) }

  /// Sends all of `bytes` as the socket takes it; false once the listener has closed the connection.
  public func write(_ bytes: [UInt8]) async throws -> Bool {
    var sent = 0
    let started = ContinuousClock.now
    while sent < bytes.count {
      let count = bytes[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, noSignal) }
      if count > 0 {
        sent += count
        continue
      }
      guard errno == EAGAIN || errno == EWOULDBLOCK else { return false }
      guard ContinuousClock.now - started < testWaitLimit else { throw Unsent() }
      try await Task.sleep(for: .milliseconds(1))
    }
    return true
  }

  /// Sends of `text` what the socket takes, until it is all sent or the socket has taken nothing for `stall`, as
  /// once the listener has stopped reading it. The bytes sent.
  public func sendWhileTaken(_ text: String, untilStalledFor stall: Duration) async throws -> Int {
    try await sendWhileTaken(Array(text.utf8), untilStalledFor: stall)
  }

  /// Sends of `bytes` what the socket takes, until they are all sent or the socket has taken nothing for `stall`. The
  /// bytes sent.
  public func sendWhileTaken(_ bytes: [UInt8], untilStalledFor stall: Duration) async throws -> Int {
    var sent = 0
    var lastTaken = ContinuousClock.now
    while sent < bytes.count {
      let count = bytes[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, noSignal) }
      if count > 0 {
        sent += count
        lastTaken = .now
        continue
      }
      guard errno == EAGAIN || errno == EWOULDBLOCK, ContinuousClock.now - lastTaken < stall else { break }
      try await Task.sleep(for: .milliseconds(1))
    }
    return sent
  }

  /// One read of at most `count` bytes of what has arrived, and how the connection stands. Nothing when nothing has
  /// arrived and it is open.
  public func read(atMost count: Int = 16 << 10) -> Received {
    var buffer = [UInt8](repeating: 0, count: count)
    let read = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
    if read > 0 { return Received(bytes: Array(buffer.prefix(read)), ending: .open) }
    if read == 0 { return Received(bytes: [], ending: .closed) }
    if errno == EAGAIN || errno == EWOULDBLOCK { return Received(bytes: [], ending: .open) }
    return Received(bytes: [], ending: .reset)
  }

  /// The bytes that have arrived and not been read, as the socket's kernel counts them; nil when it cannot say.
  public var unread: Int? {
    var count: Int32 = 0
    #if canImport(Darwin)
      var length = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(descriptor, SOL_SOCKET, SO_NREAD, &count, &length) == 0 else { return nil }
    #else
      let control: @convention(c) (CInt, CUnsignedLong, UnsafeMutableRawPointer) -> CInt = ioctl
      guard control(descriptor, CUnsignedLong(FIONREAD), &count) == 0 else { return nil }
    #endif
    return Int(count)
  }

  /// What has arrived so far, and how the connection stands.
  public func drain() -> Received {
    var drained = Received(bytes: [], ending: .open)
    while true {
      let read = read()
      drained.bytes += read.bytes
      drained.ending = read.ending
      if read.ending != .open || read.bytes.isEmpty { return drained }
    }
  }

  /// What arrives until `done` holds of it, the listener ends the connection, or `timeout` passes. It reads once more
  /// after the timeout, so a stall past it is not taken for silence.
  public func receive(within timeout: Duration, until done: ([UInt8]) -> Bool) async throws -> Received {
    var received = Received(bytes: [], ending: .open)
    let started = ContinuousClock.now
    while true {
      let read = read()
      received.bytes += read.bytes
      received.ending = read.ending
      if read.ending != .open || done(received.bytes) { return received }
      if read.bytes.isEmpty {
        guard ContinuousClock.now - started < timeout else { return received }
        try await Task.sleep(for: .milliseconds(1))
      }
    }
  }

  /// Sends `body` as fast as the listener takes it, as a client that does not read before it has sent would, reading
  /// meanwhile, until the listener ends the connection. What is left of the body once it does is not sent. Fails past
  /// the tests' bound.
  public func sendWhileReceiving(_ body: [UInt8]) async throws -> Received {
    var received = Received(bytes: [], ending: .open)
    var sent = 0
    let started = ContinuousClock.now
    while true {
      var moved = false
      if sent < body.count {
        let count = body[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, noSignal) }
        if count > 0 {
          sent += count
          moved = true
        }
      }
      let read = drain()
      received.bytes += read.bytes
      received.ending = read.ending
      if read.ending != .open { return received }
      if !moved && read.bytes.isEmpty {
        guard ContinuousClock.now - started < testWaitLimit else { throw StillOpen() }
        try await Task.sleep(for: .milliseconds(1))
      }
    }
  }
}

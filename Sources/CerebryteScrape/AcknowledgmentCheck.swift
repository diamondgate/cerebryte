import Logging

#if canImport(Glibc)
  import Glibc
#endif

/// What a listener's start found of whether the kernel counts the bytes of a connection its client has acknowledged,
/// so that its waits can read the count (``WriteStallBound``). On Linux the start makes a loopback connection of its
/// own and sends on it (``probe(readingTCPInfo:)``); macOS makes no check.
enum AcknowledgmentCheck: Equatable, Sendable {
  case available
  /// `TCP_INFO` returned fewer bytes than reach the end of `tcpi_bytes_acked`.
  case shortTCPInfo(length: Int)
  /// A call of the check failed.
  case failed(call: Call, errno: Int32)
  /// A wait of the check outlasted its bound.
  case timedOut(call: Call)
  /// The kernel counted fewer bytes acknowledged than the check sent, its bound having passed: a stack that keeps
  /// `tcpi_bytes_acked` at 0 reports so.
  case acknowledgedShort(acknowledged: Int, sent: Int)

  /// The calls of the check, by the names they are logged with.
  enum Call: String, Sendable {
    case socket, setsockopt, bind, listen, getsockname, connect, poll, send, getsockopt
  }

  /// The bytes of the kernel's `struct tcp_info` through `tcpi_bytes_acked`, a `__u64` at byte 120
  /// (include/uapi/linux/tcp.h).
  static let tcpInfoBytesNeeded = 128
  /// The bytes the check sends, which its peer's kernel must acknowledge.
  static let probeBytes = 16 << 10
  /// The receive buffer the check sets on its listener, before it listens, so that the connection pending on it has
  /// one large enough to hold ``probeBytes`` unread whatever the kernel's default.
  static let probeReceiveBufferBytes: CInt = 256 << 10
  /// How long the check may take, every wait of it together, so that a broken stack delays its listener's start by no
  /// more.
  static let probeBound = Duration.seconds(1)

  /// Whether a `TCP_INFO` of `tcpInfoLength` bytes reaches the end of `tcpi_bytes_acked`.
  static func reachesBytesAcknowledged(tcpInfoLength: Int) -> Bool { tcpInfoLength >= tcpInfoBytesNeeded }

  /// What the check finds once the kernel counts `acknowledged` of the `sent` bytes it sent.
  init(acknowledged: Int, sent: Int) {
    self = acknowledged >= sent ? .available : .acknowledgedShort(acknowledged: acknowledged, sent: sent)
  }

  /// What it found, for the line it is logged with; nil when the count is available.
  var found: Logger.Metadata? {
    switch self {
    case .available: nil
    case .shortTCPInfo(let length): ["reason": "tcp_info_short", "tcp_info_length": "\(length)"]
    case .failed(let call, let errno):
      ["reason": "call_failed", "call": "\(call.rawValue)", "errno": "\(errno)"]
    case .timedOut(let call): ["reason": "timed_out", "call": "\(call.rawValue)"]
    case .acknowledgedShort(let acknowledged, let sent):
      ["reason": "acknowledged_short", "acknowledged": "\(acknowledged)", "sent": "\(sent)"]
    }
  }
}

#if os(Linux)
  /// The kernel's `struct tcp_info` through `tcpi_bytes_acked`, its 16th 64-bit word (include/uapi/linux/tcp.h).
  /// Glibc's `tcp_info` stops before it.
  typealias TCPInfoPrefix = InlineArray<16, UInt64>

  /// One read of a socket's `TCP_INFO`: the length the kernel returned and `tcpi_bytes_acked`, or the errno of the
  /// call that failed.
  enum TCPInfoReading: Equatable, Sendable {
    case read(length: Int, acknowledged: UInt64)
    case failed(errno: Int32)
  }

  extension AcknowledgmentCheck {
    /// Connects to a loopback listener of its own, sends ``probeBytes`` on the connection, and reads the sender's
    /// `tcpi_bytes_acked` until it counts them all or ``probeBound`` has passed. The listener never accepts: the
    /// kernel completes the connection and acknowledges the bytes into its receive buffer, which holds them unread, so
    /// no socket is made without `SOCK_CLOEXEC`, as `accept` would make one. The listener's receive buffer is set to
    /// ``probeReceiveBufferBytes`` before it listens, so the pending connection takes it on, whatever the kernel's
    /// default. It uses IPv4, or IPv6 where it cannot make, size or bind an IPv4 listener. Every socket is nonblocking,
    /// every wait is bounded by what is left of ``probeBound``, and every socket is closed on every path. It blocks its caller for at most about ``probeBound``, so a listener runs it as it is made, before it
    /// listens, never on an event loop.
    static func probe(readingTCPInfo read: (CInt) -> TCPInfoReading = readTCPInfo) -> AcknowledgmentCheck {
      let deadline = ContinuousClock.now + probeBound
      var bound = boundListener(AF_INET)
      if case .failed = bound { bound = boundListener(AF_INET6) }
      let listener: CInt
      let family: CInt
      switch bound {
      case .bound(let descriptor, let boundFamily):
        listener = descriptor
        family = boundFamily
      case .failed(let check): return check
      }
      defer { close(listener) }
      guard Glibc.listen(listener, 1) == 0 else { return .failed(call: .listen, errno: errno) }
      var address = sockaddr_storage()
      var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
      guard withSocketAddress(&address, { getsockname(listener, $0, &length) }) == 0 else {
        return .failed(call: .getsockname, errno: errno)
      }
      let sender = openSocket(family)
      guard sender >= 0 else { return .failed(call: .socket, errno: errno) }
      defer { close(sender) }
      if let failed = connect(sender, to: &address, length: length, until: deadline) { return failed }
      if let failed = send(probeBytes, on: sender, until: deadline) { return failed }
      while true {
        switch read(sender) {
        case .failed(let errno): return .failed(call: .getsockopt, errno: errno)
        case .read(let length, _) where !reachesBytesAcknowledged(tcpInfoLength: length):
          return .shortTCPInfo(length: length)
        case .read(_, let acknowledged):
          let check = AcknowledgmentCheck(acknowledged: Int(clamping: acknowledged), sent: probeBytes)
          guard check != .available, ContinuousClock.now < deadline else { return check }
        }
        usleep(1_000)
      }
    }

    /// A loopback listener of its own, made, sized and bound but not yet listening.
    private enum Bound {
      case bound(descriptor: CInt, family: CInt)
      /// What the check finds of the call that failed; the socket, if made, is closed.
      case failed(AcknowledgmentCheck)
    }

    /// A socket of `family` with a receive buffer of ``probeReceiveBufferBytes``, bound to the loopback address at a
    /// port the kernel chooses.
    private static func boundListener(_ family: CInt) -> Bound {
      let descriptor = openSocket(family)
      guard descriptor >= 0 else { return .failed(.failed(call: .socket, errno: errno)) }
      var receiveBuffer = probeReceiveBufferBytes
      let sized = setsockopt(
        descriptor, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<CInt>.size))
      guard sized == 0 else { return closing(descriptor, .failed(call: .setsockopt, errno: errno)) }
      var address = loopback(family)
      let length = socklen_t(
        family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
      guard withSocketAddress(&address, { bind(descriptor, $0, length) }) == 0 else {
        return closing(descriptor, .failed(call: .bind, errno: errno))
      }
      return .bound(descriptor: descriptor, family: family)
    }

    /// Closes `descriptor` once `failure`, and the errno in it, have been read.
    private static func closing(_ descriptor: CInt, _ failure: AcknowledgmentCheck) -> Bound {
      close(descriptor)
      return .failed(failure)
    }

    /// The socket's `TCP_INFO`, read as far as `tcpi_bytes_acked`.
    static func readTCPInfo(_ descriptor: CInt) -> TCPInfoReading {
      var info = TCPInfoPrefix(repeating: 0)
      var length = socklen_t(MemoryLayout<TCPInfoPrefix>.size)
      let result = withUnsafeMutableBytes(of: &info) {
        getsockopt(descriptor, CInt(IPPROTO_TCP), TCP_INFO, $0.baseAddress, &length)
      }
      guard result == 0 else { return .failed(errno: errno) }
      return .read(length: Int(length), acknowledged: info[15])
    }

    /// A nonblocking TCP socket of `family`, closed on exec; below 0, with errno set, when it cannot be made.
    private static func openSocket(_ family: CInt) -> CInt {
      socket(
        family, CInt(bitPattern: SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue | SOCK_NONBLOCK.rawValue), 0)
    }

    /// The loopback address of `family`, at port 0 for the kernel to choose.
    private static func loopback(_ family: CInt) -> sockaddr_storage {
      var storage = sockaddr_storage()
      withUnsafeMutableBytes(of: &storage) { bytes in
        if family == AF_INET {
          var address = sockaddr_in()
          address.sin_family = sa_family_t(AF_INET)
          address.sin_addr.s_addr = inet_addr("127.0.0.1")
          bytes.storeBytes(of: address, as: sockaddr_in.self)
        } else {
          var address = sockaddr_in6()
          address.sin6_family = sa_family_t(AF_INET6)
          address.sin6_addr = in6addr_loopback
          bytes.storeBytes(of: address, as: sockaddr_in6.self)
        }
      }
      return storage
    }

    private static func withSocketAddress<Result>(
      _ storage: inout sockaddr_storage, _ body: (UnsafeMutablePointer<sockaddr>) -> Result
    ) -> Result {
      withUnsafeMutablePointer(to: &storage) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body) }
    }

    /// Connects `descriptor` to `address`; what the check finds when it cannot by `deadline`, or nil once connected.
    private static func connect(
      _ descriptor: CInt, to address: inout sockaddr_storage, length: socklen_t,
      until deadline: ContinuousClock.Instant
    ) -> AcknowledgmentCheck? {
      if withSocketAddress(&address, { Glibc.connect(descriptor, $0, length) }) == 0 { return nil }
      guard errno == EINPROGRESS else { return .failed(call: .connect, errno: errno) }
      if let unready = wait(for: POLLOUT, on: descriptor, until: deadline, call: .connect) { return unready }
      var error: CInt = 0
      var errorLength = socklen_t(MemoryLayout<CInt>.size)
      guard getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &errorLength) == 0 else {
        return .failed(call: .getsockopt, errno: errno)
      }
      return error == 0 ? nil : .failed(call: .connect, errno: error)
    }

    /// Sends `count` bytes on `descriptor` as it takes them; what the check finds when it cannot by `deadline`, or nil
    /// once all are sent.
    private static func send(
      _ count: Int, on descriptor: CInt, until deadline: ContinuousClock.Instant
    ) -> AcknowledgmentCheck? {
      let bytes = [UInt8](repeating: 0x61, count: count)
      var sent = 0
      while sent < count {
        guard ContinuousClock.now < deadline else { return .timedOut(call: .send) }
        let wrote = bytes[sent...].withUnsafeBytes {
          Glibc.send(descriptor, $0.baseAddress, $0.count, CInt(MSG_NOSIGNAL))
        }
        if wrote >= 0 {
          sent += wrote
          continue
        }
        guard errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR else {
          return .failed(call: .send, errno: errno)
        }
        if let unready = wait(for: POLLOUT, on: descriptor, until: deadline, call: .send) { return unready }
      }
      return nil
    }

    /// Waits for `events` on `descriptor` until `deadline`; what the check finds when they do not come, or nil once
    /// they have.
    private static func wait(
      for events: CInt, on descriptor: CInt, until deadline: ContinuousClock.Instant, call: Call
    ) -> AcknowledgmentCheck? {
      while true {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero else { return .timedOut(call: call) }
        var ready = pollfd(fd: descriptor, events: Int16(events), revents: 0)
        let polled = poll(&ready, 1, CInt((left / .milliseconds(1)).rounded(.up)))
        if polled > 0 { return nil }
        if polled < 0, errno != EINTR { return .failed(call: .poll, errno: errno) }
      }
    }
  }
#endif

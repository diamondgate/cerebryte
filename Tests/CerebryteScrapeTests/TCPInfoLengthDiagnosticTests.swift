import Testing

#if canImport(Glibc)
  import Glibc
#endif

// TEMPORARY DIAGNOSTIC for issue #244, to be reverted by a later commit. It prints, on Linux CI, the length the
// kernel returns for TCP_INFO on a fresh, unconnected TCP socket, as the listener's startup check would read it:
// asked for the 128 bytes through `tcpi_bytes_acked`, and for 512 to show the kernel's whole struct. It asserts
// nothing and catches nothing that could fail: it must never fail CI except by failing to compile. Rows start with
// `diag244`.

#if canImport(Glibc)
  /// The length TCP_INFO returns when asked for `requested` bytes, or the errno of the call that failed.
  private func tcpInfoLength(requested: Int) -> String {
    let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    guard descriptor >= 0 else { return "socket-errno=\(errno)" }
    defer { close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: requested)
    var length = socklen_t(requested)
    let result = buffer.withUnsafeMutableBytes {
      getsockopt(descriptor, CInt(IPPROTO_TCP), TCP_INFO, $0.baseAddress, &length)
    }
    guard result == 0 else { return "getsockopt-errno=\(errno)" }
    return "optlen=\(length)"
  }
#endif

/// Prints the rows; asserts nothing (see the comment at the top of the file).
@Test(.timeLimit(.minutes(1))) func diagnosticTCPInfoLengthAtStartup() {
  #if canImport(Glibc)
    print("diag244 startup-check requested=128 \(tcpInfoLength(requested: 128))")
    print("diag244 startup-check requested=512 \(tcpInfoLength(requested: 512))")
  #else
    print("diag244 startup-check not-linux")
  #endif
}

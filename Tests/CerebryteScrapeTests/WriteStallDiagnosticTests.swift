import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import Synchronization
import Testing

@testable import CerebryteScrape

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

// TEMPORARY DIAGNOSTIC for issue #244, to be reverted by a later commit. It prints, on each platform's CI log, how a
// listener's kernel reports the bytes of an answer its client has acknowledged, beside what the rate rule counts
// today (bytes the kernel took), for one answer and for a pipelined second answer that begins a wait while the
// first is still buffered. It asserts nothing about the rule: it must never fail CI except by failing to compile.
// Every error is caught and printed, no expectation is recorded, and each case is bounded well inside its limit.
// Rows start with `diag244`.

/// The rule's settings in the cases: those of `aReaderAtTwiceTheRateGetsALargeAnswerWhole`.
private let diagnosticRate: Int64 = 256 << 10
private let diagnosticAllowanceSeconds: Int64 = 1
private let diagnosticReaderBytesPerSecond = 512 << 10
private let diagnosticLargeAnswer = 4 << 20
/// How long the client reads at most, so a case ends well inside its time limit.
private let diagnosticReadingSeconds = 12.5

/// The prefix of the kernel's `struct tcp_info` up to and including `tcpi_bytes_acked`, at offset 120: Glibc's own
/// `tcp_info` stops before it. The kind of value the change in #244 would read.
private typealias TCPInfoPrefix = InlineArray<16, UInt64>
/// The same prefix in 32-bit words, through `tcpi_notsent_bytes` at offset 144 (word 36).
private typealias TCPInfoWords = InlineArray<40, UInt32>

/// What one case's client has done: its socket, and the bytes it has read. Shared between the reading thread and
/// the listener's event loop, which reads what the client's kernel holds unread.
private final class DiagnosticClient: Sendable {
  let descriptor = Atomic<Int32>(-1)
  let read = Atomic<Int>(0)
  let started = Mutex<ContinuousClock.Instant?>(nil)

  /// Milliseconds since the requests were sent.
  var elapsedMilliseconds: Int {
    guard let started = started.withLock({ $0 }) else { return -1 }
    let (seconds, attoseconds) = (ContinuousClock.now - started).components
    return Int(seconds * 1000 + attoseconds / 1_000_000_000_000_000)
  }

  /// Bytes that have arrived in the client's kernel and not yet been read.
  var unread: Int {
    let descriptor = descriptor.load(ordering: .relaxed)
    guard descriptor >= 0 else { return -1 }
    var count: Int32 = 0
    #if canImport(Darwin)
      var length = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(descriptor, SOL_SOCKET, SO_NREAD, &count, &length) == 0 else { return -1 }
    #else
      let control: @convention(c) (CInt, CUnsignedLong, UnsafeMutableRawPointer) -> CInt = ioctl
      guard control(descriptor, CUnsignedLong(FIONREAD), &count) == 0 else { return -1 }
    #endif
    return Int(count)
  }
}

/// The kernel's account of a connection's bytes at one moment.
private struct KernelView {
  /// Bytes the client has acknowledged since the connection opened, as the kernel reports it.
  var acknowledged: Int?
  /// Darwin: bytes in the send buffer, unacknowledged or unsent (`SO_NWRITE`).
  var queued: Int?
  /// Linux: bytes the kernel holds unsent (`tcpi_notsent_bytes`).
  var notSent: Int?
  /// Whether reading a socket option through `SocketOptionProvider` completed before it returned.
  var completedInline: Bool
}

private func kernelView(_ channel: any Channel, took: Int) -> KernelView {
  guard let provider = channel as? SocketOptionProvider else {
    return KernelView(acknowledged: nil, queued: nil, notSent: nil, completedInline: false)
  }
  var prefix: TCPInfoPrefix?
  #if canImport(Darwin)
    // Read as Linux would read TCP_INFO, here with TCP_CONNECTION_INFO, only to see the future complete inline.
    let info: EventLoopFuture<TCPInfoPrefix> = provider.unsafeGetSocketOption(
      level: .tcp, name: .tcp_connection_info)
    info.assumeIsolated().whenSuccess { prefix = $0 }
    let option = ChannelOptions.Types.SocketOption(
      level: .socket, name: NIOBSDSocket.Option(rawValue: SO_NWRITE))
    let queued = (try? channel.syncOptions?.getOption(option)).map { Int($0) }
    return KernelView(
      acknowledged: queued.map { took - $0 }, queued: queued, notSent: nil, completedInline: prefix != nil)
  #else
    let info: EventLoopFuture<TCPInfoPrefix> = provider.unsafeGetSocketOption(level: .tcp, name: .tcp_info)
    info.assumeIsolated().whenSuccess { prefix = $0 }
    var words: TCPInfoWords?
    let wordsInfo: EventLoopFuture<TCPInfoWords> = provider.unsafeGetSocketOption(
      level: .tcp, name: .tcp_info)
    wordsInfo.assumeIsolated().whenSuccess { words = $0 }
    return KernelView(
      acknowledged: prefix.map { Int($0[15]) }, queued: nil, notSent: words.map { Int($0[36]) },
      completedInline: prefix != nil)
  #endif
}

/// The kernel's release, and the sizes of the types read.
private func platformLine() -> String {
  #if canImport(Darwin)
    let release = ProcessInfo.processInfo.operatingSystemVersionString
    let sizes = "tcp_connection_info=\(MemoryLayout<tcp_connection_info>.size)"
  #else
    let release =
      (try? String(contentsOfFile: "/proc/sys/kernel/osrelease", encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
    let sizes = "Glibc.tcp_info=\(MemoryLayout<tcp_info>.size)"
  #endif
  return "release=\(release) \(sizes) TCPInfoPrefix=\(MemoryLayout<TCPInfoPrefix>.size) "
    + "TCPInfoWords=\(MemoryLayout<TCPInfoWords>.size)"
}

private func printRow(_ text: String) { print("diag244 \(text)") }

private func describe(_ value: Int?) -> String { value.map(String.init) ?? "nil" }

/// Sits next to the socket, before the write bounds, and follows the waits as ``WriteStallBound`` does: one begins
/// at a flush after which bytes are left unsent, when none is under way, and is looked at every second from its
/// start until a look finds nothing unsent. It prints a row at each starting flush, every 250 ms, and at each look,
/// and passes everything on unchanged.
private final class KernelSampler: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = NIOAny
  typealias OutboundIn = IOData
  typealias OutboundOut = IOData

  private struct Wait {
    let began: NIODeadline
    let tookBefore: Int
    let acknowledgedBefore: Int?
    var samples = 0
  }

  private let label: String
  private let client: DiagnosticClient
  private var written = 0
  private var wait: Wait?
  private var sample: Scheduled<Void>?

  init(label: String, client: DiagnosticClient) {
    self.label = label
    self.client = client
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    written += unwrapOutboundIn(data).readableBytes
    context.write(data, promise: promise)
  }

  func flush(context: ChannelHandlerContext) {
    guard wait == nil, let unsentBefore = unsent(context), unsentBefore > 0 else {
      context.flush()
      return
    }
    let tookBefore = written - unsentBefore
    let before = kernelView(context.channel, took: tookBefore)
    context.flush()
    guard let unsentAfter = unsent(context), unsentAfter > 0 else { return }
    let after = kernelView(context.channel, took: written - unsentAfter)
    printRow(
      "\(label) t=\(client.elapsedMilliseconds) wait-begins written=\(written) unsentBefore=\(unsentBefore) "
        + "unsentAfter=\(unsentAfter) tookBefore=\(tookBefore) tookByFlush=\(unsentBefore - unsentAfter) "
        + "ackedBefore=\(describe(before.acknowledged)) ackedAfter=\(describe(after.acknowledged)) "
        + "queuedBefore=\(describe(before.queued)) notSentBefore=\(describe(before.notSent)) "
        + "notSentAfter=\(describe(after.notSent)) inline=\(before.completedInline) "
        + "clientUnread=\(client.unread) clientRead=\(client.read.load(ordering: .relaxed))")
    wait = Wait(began: context.eventLoop.now, tookBefore: tookBefore, acknowledgedBefore: before.acknowledged)
    sampleAgain(context)
  }

  private func sampleAgain(_ context: ChannelHandlerContext) {
    sample = context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(250)) {
      self.sampled(context)
    }
  }

  private func sampled(_ context: ChannelHandlerContext) {
    guard var wait, let unsent = unsent(context) else { return }
    wait.samples += 1
    let look = wait.samples % 4 == 0
    let took = written - unsent
    let view = kernelView(context.channel, took: took)
    let read = client.read.load(ordering: .relaxed)
    let unread = client.unread
    let received = unread >= 0 ? unread + read : -1
    let waitedNanoseconds = (context.eventLoop.now - wait.began).nanoseconds
    let held = Double(waitedNanoseconds) / 1e9 - Double(diagnosticAllowanceSeconds)
    let floor = held > 0 ? Double(diagnosticRate) * held : 0
    let tookSince = took - wait.tookBefore
    let ackedSince = zip(view.acknowledged, wait.acknowledgedBefore).map { $0 - $1 }
    var rule = ""
    if look {
      let tookRule = Double(tookSince) < floor ? "SHORT" : "ok"
      let ackedRule = ackedSince.map { Double($0) < floor ? "SHORT" : "ok" } ?? "nil"
      rule = " floor=\(Int(floor)) tookRule=\(tookRule) ackedRule=\(ackedRule)"
    }
    printRow(
      "\(label) t=\(client.elapsedMilliseconds) \(look ? "look" : "sample") unsent=\(unsent) took=\(took) "
        + "tookSince=\(tookSince) acked=\(describe(view.acknowledged)) ackedSince=\(describe(ackedSince)) "
        + "queued=\(describe(view.queued)) notSent=\(describe(view.notSent)) clientUnread=\(unread) "
        + "clientRead=\(read) clientReceived=\(received) "
        + "ackedMinusReceived=\(describe(view.acknowledged.map { $0 - received }))\(rule)")
    if look && unsent == 0 {
      printRow("\(label) t=\(client.elapsedMilliseconds) wait-ends")
      self.wait = nil
      return
    }
    self.wait = wait
    sampleAgain(context)
  }

  func channelInactive(context: ChannelHandlerContext) {
    sample?.cancel()
    printRow("\(label) t=\(client.elapsedMilliseconds) connection-closed written=\(written)")
    context.fireChannelInactive()
  }

  private func unsent(_ context: ChannelHandlerContext) -> Int? {
    try? context.channel.syncOptions?.getOption(.bufferedWritableBytes)
  }
}

private func zip(_ first: Int?, _ second: Int?) -> (Int, Int)? {
  guard let first, let second else { return nil }
  return (first, second)
}

/// A listener's connections as `base` sets them up, with a ``KernelSampler`` next to the socket.
private struct Sampled<Base: ServerChildChannel>: ServerChildChannel {
  let base: Base
  let label: String
  let client: DiagnosticClient

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Base.Value> {
    channel.eventLoop.makeCompletedFuture {
      try channel.pipeline.syncOperations.addHandler(KernelSampler(label: label, client: client))
    }
    .flatMap { base.setup(channel: channel, logger: logger) }
  }

  func handle(value: Base.Value, logger: Logger) async { await base.handle(value: value, logger: logger) }
}

/// Connects a blocking socket to `port` on 127.0.0.1, whose reads give up after 200 ms.
private func diagnosticSocket(port: Int) -> Int32? {
  #if canImport(Glibc)
    let descriptor = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
  #else
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
  #endif
  guard descriptor >= 0 else { return nil }
  var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
  setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
  var address = sockaddr_in()
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = in_port_t(UInt16(port).bigEndian)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  guard connected == 0 else {
    close(descriptor)
    return nil
  }
  return descriptor
}

/// Sends `requests`, then reads at ``diagnosticReaderBytesPerSecond`` on average from then, on a thread of its own,
/// until `total` bytes have arrived, the listener ends the connection, or ``diagnosticReadingSeconds`` pass.
private func readPaced(_ client: DiagnosticClient, requests: String, total: Int) async -> String {
  await withCheckedContinuation { continuation in
    Thread.detachNewThread {
      let descriptor = client.descriptor.load(ordering: .relaxed)
      let bytes = Array(requests.utf8)
      var sent = 0
      while sent < bytes.count {
        let count = bytes[sent...].withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
        guard count > 0 else { break }
        sent += count
      }
      let started = ContinuousClock.now
      client.started.withLock { $0 = started }
      var buffer = [UInt8](repeating: 0, count: 64 << 10)
      var read = 0
      var ending = "complete"
      while read < total {
        let elapsed = (ContinuousClock.now - started) / .seconds(1)
        guard elapsed < diagnosticReadingSeconds else {
          ending = "reading-bound"
          break
        }
        let allowed = Int(Double(diagnosticReaderBytesPerSecond) * elapsed) - read
        guard allowed > 0 else {
          Thread.sleep(forTimeInterval: 0.005)
          continue
        }
        let count = buffer.withUnsafeMutableBytes {
          recv(descriptor, $0.baseAddress, min(allowed, $0.count), 0)
        }
        if count > 0 {
          read += count
          client.read.store(read, ordering: .relaxed)
        } else if count == 0 {
          ending = "closed"
          break
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
          ending = "reset"
          break
        }
      }
      continuation.resume(returning: "ending=\(ending) read=\(read) after=\(client.elapsedMilliseconds)ms")
    }
  }
}

/// One case: a client that asks for a first answer of `firstBytes` (none when 0) and a 4 MiB answer in one send,
/// and reads at twice the rate from then, with the rows the sampler prints and how the connection ended. The first
/// answers' sizes span what a kernel takes at once: where one is taken whole, the 4 MiB answer begins a wait while
/// it is still buffered, the pipelining case of #244.
private func diagnose(firstBytes: Int) async throws {
  let label = "first=\(firstBytes)"
  printRow("\(label) \(platformLine())")
  let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 1_700_000_000)
  let logger = Logger(label: "diag244") { _ in SwiftLogNoOpLogHandler() }
  let stalls = WriteStalls(
    listener: .scrape, allowanceSeconds: diagnosticAllowanceSeconds, minimumBytesPerSecond: diagnosticRate,
    maximumWaitSeconds: 60, metrics: metrics, clock: ManualClock(1_700_000_000), logger: logger)
  let client = DiagnosticClient()
  let router = Router()
  router.get("/first") { _, _ in ByteBuffer(repeating: 0x62, count: firstBytes) }
  router.get("/large") { _, _ in ByteBuffer(repeating: 0x61, count: diagnosticLargeAnswer) }
  let listening = Mutex<Int?>(nil)
  let application = Application(
    router: router,
    server: HTTPServerBuilder { responder in
      Sampled(
        base: ClosingStalledConnections(
          base: HTTP1Channel(responder: responder, configuration: .init(idleTimeout: .seconds(60))),
          stalls: stalls),
        label: label, client: client)
    },
    configuration: .init(address: .hostname("127.0.0.1", port: 0)),
    onServerRunning: { channel in listening.withLock { $0 = channel.localAddress?.port } },
    logger: logger)
  let running = Task { try await application.run() }
  defer { running.cancel() }
  try await eventually(timeout: .seconds(10)) { listening.withLock { $0 } != nil }
  guard let port = listening.withLock({ $0 }), let descriptor = diagnosticSocket(port: port) else {
    printRow("\(label) error=no-connection")
    return
  }
  defer { close(descriptor) }
  client.descriptor.store(descriptor, ordering: .relaxed)
  let large = "GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n"
  let requests = firstBytes > 0 ? "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n" + large : large
  let ending = await readPaced(client, requests: requests, total: firstBytes + diagnosticLargeAnswer)
  let closedAtTheRate =
    metrics.value(MetricCatalog.listenerWriteStallClosedTotal, ["listener": "scrape"]) ?? 0
  printRow("\(label) result \(ending) currentRuleClosedAtTheRate=\(closedAtTheRate)")
  running.cancel()
  _ = try? await value(of: running, within: .seconds(3))
}

/// Prints the rows; asserts nothing (see the comment at the top of the file).
@Test(.timeLimit(.minutes(1)), .serialized, arguments: [0, 256 << 10, 1 << 20, 2 << 20])
func diagnosticKernelAcknowledgedBytesDuringAWait(firstBytes: Int) async {
  do {
    try await diagnose(firstBytes: firstBytes)
  } catch {
    printRow("first=\(firstBytes) error=\(error)")
  }
}

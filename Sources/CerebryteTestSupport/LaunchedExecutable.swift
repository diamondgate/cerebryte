import Foundation
import Synchronization

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// One of the package's own executables, run as a real process by a test. Its standard output and error go to one
/// file, read as it grows. It is stopped by its PID when the test stops it, and killed when the test releases it, or
/// when the test process dies without doing either. Anything it was given to keep, such as its state directory, is
/// not released before it has exited.
public final class LaunchedExecutable {
  public let arguments: [String]
  private let process: Process
  private let outputPath: String
  private let exit = ExitLatch()
  private let kept: Kept

  /// Starts `name`, from the products directory the tests were built into, with `arguments`; its output goes to a
  /// file in `outputDirectory`. `keeping` is held until the process has stopped. A shell starts the watchdog that
  /// ends the process with this one, then becomes the process, so its PID is the process's own. With a
  /// `descriptorLimit`, the process may open no more descriptors than that: the shell sets its soft limit, leaving
  /// the hard one as it is.
  public convenience init(
    _ name: String, arguments: [String], outputIn outputDirectory: TemporaryDirectory,
    keeping: AnyObject? = nil, descriptorLimit: Int64? = nil
  ) throws {
    try self.init(
      executableAt: Self.path(of: name), arguments: arguments, outputIn: outputDirectory, keeping: keeping,
      descriptorLimit: descriptorLimit)
  }

  /// As the public initializer, for an executable at any path, such as a system tool the harness is tested with.
  package init(
    executableAt executable: String, arguments: [String], outputIn outputDirectory: TemporaryDirectory,
    keeping: AnyObject? = nil, descriptorLimit: Int64? = nil
  ) throws {
    let name = URL(fileURLWithPath: executable).lastPathComponent
    self.arguments = arguments
    outputPath = outputDirectory.file("\(name)-\(UUID().uuidString).log")
    guard FileManager.default.createFile(atPath: outputPath, contents: nil),
      let output = FileHandle(forWritingAtPath: outputPath)
    else { throw LaunchFailed(reason: "could not make \(outputPath)") }
    defer { try? output.close() }
    let limit = descriptorLimit.map { "ulimit -S -n \($0) && " } ?? ""
    process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", "\(endingWithItsParent)\n\(limit)exec \"$0\" \"$@\"", executable] + arguments
    // Nothing is written to it: it reaches its end when this process closes it or dies. Closed on exec, so that
    // no other process launched meanwhile holds it open.
    let lifeline = Pipe()
    guard fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
      throw LaunchFailed(reason: "could not keep the watchdog's pipe from other processes")
    }
    process.standardInput = lifeline
    process.standardOutput = output
    process.standardError = output
    kept = Kept(keeping)
    // The handler holds `keeping` until the process has exited, however soon this object is released.
    let heldUntilExit = HeldUntilExit(kept)
    _ = waitsForExitsAtExit
    unreportedExits.enter()
    process.terminationHandler = { [exit] process in
      try? lifeline.fileHandleForWriting.close()
      exit.record(process.terminationStatus)
      heldUntilExit.release()
      unreportedExits.leave()
    }
    do {
      try process.run()
    } catch {
      unreportedExits.leave()
      throw error
    }
  }

  deinit {
    if isRunning { kill(processIdentifier, SIGKILL) }
  }

  /// The package's executable `name`, built beside the test bundle by `swift build --build-tests`.
  public static func path(of name: String) throws -> String {
    let products = Bundle(for: LaunchedExecutable.self).bundleURL.deletingLastPathComponent()
    let path = products.appendingPathComponent(name).path
    guard FileManager.default.isExecutableFile(atPath: path) else {
      throw LaunchFailed(
        reason: "no \(name) in \(products.path); build it first with `swift build --build-tests`")
    }
    return path
  }

  public var isRunning: Bool { exit.status == nil }

  public var processIdentifier: Int32 { process.processIdentifier }

  /// Everything the process has written so far.
  public var output: String {
    (try? String(contentsOfFile: outputPath, encoding: .utf8)) ?? ""
  }

  /// The complete log lines written so far, in order.
  public var lines: [LogLine] {
    var text = output
    if let lastNewline = text.lastIndex(of: "\n") {
      text = String(text[...lastNewline])
    } else {
      text = ""
    }
    return text.split(separator: "\n").compactMap { LogLine(String($0)) }
  }

  /// The lines written once `condition` holds of them, polled until `timeout`. A process that ends first, or a
  /// condition that never holds, fails with what the process wrote.
  @discardableResult
  public func lines(
    within timeout: Duration = testWaitLimit, until condition: ([LogLine]) -> Bool
  ) async throws -> [LogLine] {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
      let status = exit.status
      let lines = lines
      if condition(lines) { return lines }
      if let status { throw Ended(status: status, output: output) }
      guard ContinuousClock.now < deadline else { throw NotLogged(output: output) }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// The status the process exited with, once it has exited by itself within `timeout`. One still running then is
  /// stopped, and fails with what it wrote.
  public func exitStatus(within timeout: Duration = testWaitLimit) async throws -> Int32 {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while true {
      if let status = exit.status { return status }
      guard ContinuousClock.now < deadline else {
        try await stop()
        throw StillRunning(output: output)
      }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  /// `name` with `arguments`, run to its exit within `timeout`: its status and everything it wrote.
  public static func ran(
    _ name: String, _ arguments: [String], within timeout: Duration = testWaitLimit
  ) async throws -> (status: Int32, output: String) {
    let directory = try TemporaryDirectory()
    let process = try LaunchedExecutable(name, arguments: arguments, outputIn: directory, keeping: directory)
    return (try await process.exitStatus(within: timeout), process.output)
  }

  /// Ends the process if it still runs: SIGTERM, then SIGKILL if it has not exited within 5 s. Returns once it has
  /// exited, holding no thread while it waits, and not ended early by cancellation. One not seen to exit within
  /// `testWaitLimit` of SIGKILL fails.
  public nonisolated(nonsending) func stop() async throws {
    guard isRunning else { return }
    kill(processIdentifier, SIGTERM)
    if await exit.wait(within: .seconds(5)) { return }
    kill(processIdentifier, SIGKILL)
    guard await exit.wait(within: testWaitLimit) else { throw NotStopped(output: output) }
  }

  public struct LaunchFailed: Error, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
  }

  /// The process ended before what was waited for was logged.
  public struct Ended: Error, CustomStringConvertible {
    public let status: Int32
    public let output: String
    public var description: String {
      "the process ended with status \(status) before it logged it:\n\(output)"
    }
  }

  public struct NotLogged: Error, CustomStringConvertible {
    public let output: String
    public var description: String { "not logged in time:\n\(output)" }
  }

  /// The process had not exited in time, and was stopped.
  public struct StillRunning: Error, CustomStringConvertible {
    public let output: String
    public var description: String { "still running, so stopped:\n\(output)" }
  }

  /// The process was killed, and its exit was not seen in time.
  public struct NotStopped: Error, CustomStringConvertible {
    public let output: String
    public var description: String { "killed, but not seen to exit:\n\(output)" }
  }
}

/// Shell commands run before the shell becomes the executable, leaving a child of it behind: a watchdog that reads
/// the pipe on standard input to its end, then kills its parent, if it still has the one it started under. The end
/// comes when the test process dies, or, after the executable has exited and the watchdog has another parent, when
/// the test process closes the pipe. The executable itself gets `/dev/null` as standard input.
package let endingWithItsParent = """
  exec 3<&0 0</dev/null
  (
    exec >/dev/null 2>&1
    watchdog=$(exec sh -c 'echo "$PPID"')
    while read -r _; do :; done <&3
    [ "$(ps -o ppid= -p "$watchdog" | tr -d ' ')" = "$$" ] && kill -KILL "$$"
  ) &
  exec 3<&-
  """

/// An object a launched process was given to keep, held until it has exited. Never used, only released, so it may
/// be released on the thread that reports the exit.
private struct Kept: @unchecked Sendable {
  private let object: AnyObject?

  init(_ object: AnyObject?) { self.object = object }
}

/// What the termination handler holds, and releases itself, so that it is released by the time the exit counts as
/// reported, whenever the handler is.
private final class HeldUntilExit: Sendable {
  private let kept: Mutex<Kept?>

  init(_ kept: Kept) { self.kept = Mutex(kept) }

  func release() {
    let released = kept.withLock { $0.take() }
    withExtendedLifetime(released) {}
  }
}

/// The launched processes whose exit has not been reported yet.
private let unreportedExits = DispatchGroup()

/// Keeps this process from exiting before the exits are reported: a process released just before, as by the last
/// test to finish, would otherwise leave what it was given to keep, such as its state directory, behind. It was
/// killed on release, so the wait is short; the bound is for one a test never released.
private let waitsForExitsAtExit: Void = {
  _ = atexit { _ = unreportedExits.wait(timeout: .now() + 5) }
}()

/// The exit of a launched process, recorded once by its termination handler. Tasks wait for it without holding a
/// thread, so nothing waits on the run loop of the thread that launched the process.
package final class ExitLatch: Sendable {
  private struct State {
    var status: Int32?
    var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
  }

  private let state = Mutex(State())

  package init() {}

  package var status: Int32? { state.withLock { $0.status } }

  package func record(_ status: Int32) {
    let waiters = state.withLock { state in
      state.status = status
      defer { state.waiters = [:] }
      return Array(state.waiters.values)
    }
    for waiter in waiters { waiter.resume(returning: true) }
  }

  /// Whether the exit is recorded within `timeout`. The bound is timed on a dispatch queue, so it holds with every
  /// thread of the cooperative pool busy, and through cancellation.
  package nonisolated(nonsending) func wait(within timeout: Duration) async -> Bool {
    let id = UUID()
    return await withCheckedContinuation { continuation in
      let recorded = state.withLock { state in
        if state.status != nil { return true }
        state.waiters[id] = continuation
        return false
      }
      guard !recorded else { return continuation.resume(returning: true) }
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout / .seconds(1)) {
        self.state.withLock { $0.waiters.removeValue(forKey: id) }?.resume(returning: false)
      }
    }
  }
}

/// One line of the engine's log as the default handler writes it:
/// `<time> <level> <label>: <key>=<value> ... [<source>] <message>`. A value may hold spaces, so a pair runs to the
/// next ` <key>=`; the message is what follows the last `] `, which holds none of the engine's tokens.
public struct LogLine: Equatable, Sendable {
  public let level: String
  public let metadata: [String: String]
  public let message: String

  public init?(_ line: String) {
    let words = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
    guard words.count == 4, words[2].hasSuffix(":"), let close = line.range(of: "] ", options: .backwards),
      close.lowerBound >= words[3].startIndex,
      let open = line[words[3].startIndex..<close.lowerBound].range(of: "[", options: .backwards)
    else { return nil }
    level = String(words[1])
    message = String(line[close.upperBound...])
    let pairs = line[words[3].startIndex..<open.lowerBound]
    let keys = pairs.matches(of: /(?:^| )([a-z_][a-z0-9_]*)=/)
    var metadata: [String: String] = [:]
    for (index, key) in keys.enumerated() {
      let end = index + 1 < keys.count ? keys[index + 1].range.lowerBound : pairs.endIndex
      metadata[String(key.output.1)] = String(pairs[key.range.upperBound..<end]).trimmingCharacters(
        in: .whitespaces)
    }
    self.metadata = metadata
  }
}

extension Array where Element == LogLine {
  /// The `setting` and `value` of each line logged as `message`, such as `worker_setting_changed`.
  public func changedSettings(_ message: String) -> [String: String] {
    var settings: [String: String] = [:]
    for line in self where line.message == message {
      guard let setting = line.metadata["setting"] else { continue }
      settings[setting] = line.metadata["value"]
    }
    return settings
  }

  /// Whether a server logged that it listens on `address`, as `127.0.0.1:9464` or `::1:9464`: the server writes an
  /// IPv6 address without brackets.
  public func listens(on address: String) -> Bool {
    contains { $0.message == "Server started and listening on \(address)" }
  }

  /// The addresses servers logged they listen on.
  public var listeningAddresses: [String] {
    let prefix = "Server started and listening on "
    return compactMap { $0.message.hasPrefix(prefix) ? String($0.message.dropFirst(prefix.count)) : nil }
  }
}

#if canImport(Glibc)
  private let streamSocket = Int32(SOCK_STREAM.rawValue)
#else
  private let streamSocket = SOCK_STREAM
#endif

/// A loopback port bound to `host` and listening, held until released. Another process cannot take it meanwhile, so
/// a test can hold one to see what a taken port does.
public final class HeldLoopbackPort {
  public let port: Int
  private let descriptor: Int32

  public init(on host: String) throws {
    let ipv6 = host.contains(":")
    descriptor = socket(ipv6 ? AF_INET6 : AF_INET, streamSocket, 0)
    guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    do {
      port = try Self.bindAndListen(descriptor, on: host, ipv6: ipv6)
    } catch {
      close(descriptor)
      throw error
    }
  }

  deinit { close(descriptor) }

  private static func bindAndListen(_ descriptor: Int32, on host: String, ipv6: Bool) throws -> Int {
    var storage = sockaddr_storage()
    var length: socklen_t
    if ipv6 {
      var address = sockaddr_in6()
      address.sin6_family = sa_family_t(AF_INET6)
      guard inet_pton(AF_INET6, host, &address.sin6_addr) == 1 else { throw POSIXError(.EINVAL) }
      length = socklen_t(MemoryLayout<sockaddr_in6>.size)
      withUnsafeBytes(of: address) { bytes in
        withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: bytes) }
      }
    } else {
      var address = sockaddr_in()
      address.sin_family = sa_family_t(AF_INET)
      guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { throw POSIXError(.EINVAL) }
      length = socklen_t(MemoryLayout<sockaddr_in>.size)
      withUnsafeBytes(of: address) { bytes in
        withUnsafeMutableBytes(of: &storage) { $0.copyMemory(from: bytes) }
      }
    }
    let bound = withUnsafePointer(to: &storage) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) }
    }
    guard bound == 0, listen(descriptor, 1) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let named = withUnsafeMutablePointer(to: &storage) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
    }
    guard named == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let port =
      ipv6
      ? withUnsafeBytes(of: storage) { $0.load(as: sockaddr_in6.self).sin6_port }
      : withUnsafeBytes(of: storage) { $0.load(as: sockaddr_in.self).sin_port }
    return Int(UInt16(bigEndian: port))
  }
}

/// A loopback port free when asked: held, read, and released. Another process may take it before the caller binds
/// it; ``launchListening(on:attempts:ports:_:)`` tries again then.
public func freeLoopbackPort(on host: String) throws -> Int {
  try HeldLoopbackPort(on: host).port
}

/// Launches a process that listens on a port of `host` given to `launch`, by default a free one, and returns it once
/// it has logged that it listens there. A port another process took after it was found free ends the launch with
/// `Address already in use`; that race is expected, so the next port from `ports` is tried, up to `attempts` in all.
/// Any other end of the process, or a listener that does not come up in time, fails at once.
public func launchListening(
  on host: String, attempts: Int = 5, ports: (() throws -> Int)? = nil,
  _ launch: (_ port: Int) throws -> LaunchedExecutable
) async throws -> (process: LaunchedExecutable, port: Int) {
  var taken: [Int] = []
  for _ in 1...attempts {
    let port = try ports?() ?? freeLoopbackPort(on: host)
    let process = try launch(port)
    do {
      try await process.lines { $0.listens(on: "\(host):\(port)") }
      return (process, port)
    } catch let ended as LaunchedExecutable.Ended where ended.output.contains("Address already in use") {
      taken.append(port)
    }
  }
  throw LaunchedExecutable.LaunchFailed(reason: "every port tried on \(host) was taken first: \(taken)")
}

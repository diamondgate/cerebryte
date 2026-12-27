import CerebryteDeviceEnrollment
import Darwin
import Foundation
import Synchronization

/// **Development only.** A coordinator on this machine that `--send` hands a signed object to. Nothing reaches any
/// other host: the tool signs with keys that only a development fleet trusts, and talks to its own coordinator.
/// The address is checked as the worker checks its own, and must be a loopback address literal or an address of
/// one of this machine's own interfaces; the session is as the worker's: it keeps nothing between requests, goes
/// through no proxy, never follows a redirect and reads no answer larger than any a coordinator sends, a piece at a
/// time as it arrives.
struct LoopbackCoordinator {
  static let signedObjectMediaType = "application/vnd.cerebryte.signed-object"
  /// Above the largest answer: a directory reply carries up to about 2 MiB of rosters and at most 64 KiB of
  /// prekey per node, base64-encoded in JSON.
  static let answerLimit = 16 << 20

  let url: URL
  private let configuration: URLSessionConfiguration

  /// - Parameter configuration: the base configuration, hardened before use.
  init(_ address: String, configuration: URLSessionConfiguration = .ephemeral) throws {
    guard let parsed = try? CoordinatorAddress(address), parsed.isLoopback || Self.isOwnAddress(parsed.url)
    else { throw DevelopmentFleetError.coordinatorNotLoopback(address) }
    url = parsed.url
    self.configuration = Self.hardened(configuration)
  }

  /// Whether `url`'s host is an address of one of this machine's interfaces, as getifaddrs lists them now. A
  /// failed listing finds none.
  private static func isOwnAddress(_ url: URL) -> Bool {
    guard let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedHost,
      let wanted = bytes(of: host)
    else { return false }
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0 else { return false }
    defer { freeifaddrs(first) }
    var next = first
    while let entry = next {
      next = entry.pointee.ifa_next
      guard let address = entry.pointee.ifa_addr else { continue }
      let raw = UnsafeRawPointer(address)
      let found: [UInt8]? =
        switch Int32(address.pointee.sa_family) {
        case AF_INET: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { Array($0) }
        case AF_INET6: withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { Array($0) }
        default: nil
        }
      if found == wanted { return true }
    }
    return false
  }

  /// The bytes of an IPv4 address literal, or of an IPv6 one in brackets, as a URL's host writes them.
  private static func bytes(of host: String) -> [UInt8]? {
    var ipv4 = in_addr()
    if inet_pton(AF_INET, host, &ipv4) == 1 { return withUnsafeBytes(of: ipv4) { Array($0) } }
    guard host.hasPrefix("["), host.hasSuffix("]") else { return nil }
    var ipv6 = in6_addr()
    guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ipv6) == 1 else { return nil }
    return withUnsafeBytes(of: ipv6) { Array($0) }
  }

  static func hardened(_ base: URLSessionConfiguration) -> URLSessionConfiguration {
    // A copy, so the caller's configuration is left as it was; failing that, a new ephemeral one, hardened alike.
    let configuration = base.copy() as? URLSessionConfiguration ?? .ephemeral
    configuration.connectionProxyDictionary = [:]
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.urlCredentialStorage = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 60
    return configuration
  }

  /// An answer: its status, its body, and the `Retry-After` seconds it gives.
  typealias Answer = (status: Int, body: Data, retryAfterSeconds: Int64?)

  /// How often a signed object refused `verification_busy` is sent again: the coordinator refused it before any check
  /// and recorded nothing of it, so the same bytes are taken once a check is free.
  static let busyRetries = 3
  /// The longest wait taken from a refusal's `Retry-After`; a refusal that gives none, or none that is whole seconds,
  /// waits a second.
  static let longestBusyWait: Int64 = 5

  /// Sends `object` as ``send(_:to:method:)`` does, and while the coordinator refuses it 503 `verification_busy`, sends
  /// the same bytes again, up to ``busyRetries`` times, each after the `Retry-After` the refusal gives, calling
  /// `retrying` with the wait first.
  func sendWhileBusy(
    _ object: Data, to path: String, method: String,
    retrying: (_ waitSeconds: Int64) -> Void = { _ in },
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws -> (status: Int, body: Data) {
    var answer = try await send(object, to: path, method: method)
    var retries = 0
    while retries < Self.busyRetries, Self.isBusy(answer) {
      retries += 1
      let wait = min(max(answer.retryAfterSeconds ?? 1, 1), Self.longestBusyWait)
      retrying(wait)
      try await sleep(.seconds(wait))
      answer = try await send(object, to: path, method: method)
    }
    return (answer.status, answer.body)
  }

  /// Sends `object` as ``sendWhileBusy(_:to:method:retrying:sleep:)`` does, noting each wait on standard error.
  func sendNotingBusy(
    _ object: Data, to path: String, method: String = "PUT",
    sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) async throws -> (status: Int, body: Data) {
    let target = "\(url.absoluteString)\(path)"
    return try await sendWhileBusy(
      object, to: path, method: method,
      retrying: { wait in printNote("Sent to \(target): 503 verification_busy; sending again in \(wait) s") },
      sleep: sleep)
  }

  private struct Problem: Decodable {
    let reason: String
  }

  /// The `reason` of a problem answer, if it is one.
  static func reason(of body: Data) -> String? {
    (try? JSONDecoder().decode(Problem.self, from: body))?.reason
  }

  private static func isBusy(_ answer: Answer) -> Bool {
    answer.status == 503 && reason(of: answer.body) == "verification_busy"
  }

  /// Sends `object` to `path` with `method`, POST or PUT, answering the status, the body, and the `Retry-After`
  /// seconds an answer gives.
  func send(_ object: Data, to path: String, method: String = "POST") async throws -> Answer {
    let target = url.appending(path: path)
    var request = URLRequest(url: target)
    request.httpMethod = method
    request.setValue(Self.signedObjectMediaType, forHTTPHeaderField: "Content-Type")
    request.httpBody = object
    let answer = BoundedAnswer(
      limit: Self.answerLimit, tooLarge: DevelopmentFleetError.answerTooLarge(target.absoluteString))
    let session = URLSession(configuration: configuration, delegate: answer, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let task = session.dataTask(with: request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        answer.deliver(to: continuation)
        task.resume()
      }
    } onCancel: {
      task.cancel()
    }
  }
}

/// Collects an answer a piece at a time as it arrives, refusing it once it would pass `limit`, and follows no
/// redirect: one could lead off this machine.
private final class BoundedAnswer: NSObject, URLSessionDataDelegate, Sendable {
  private struct Collected {
    var status: Int?
    var retryAfterSeconds: Int64?
    var body = Data()
    var tooLarge = false
    var continuation: CheckedContinuation<LoopbackCoordinator.Answer, any Error>?
  }

  private let limit: Int
  private let tooLarge: DevelopmentFleetError
  private let collected = Mutex(Collected())

  init(limit: Int, tooLarge: DevelopmentFleetError) {
    self.limit = limit
    self.tooLarge = tooLarge
  }

  func deliver(to continuation: CheckedContinuation<LoopbackCoordinator.Answer, any Error>) {
    collected.withLock { $0.continuation = continuation }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
  ) async -> URLSession.ResponseDisposition {
    guard let http = response as? HTTPURLResponse else { return .cancel }
    return collected.withLock { collected in
      guard http.expectedContentLength <= Int64(limit) else {
        collected.tooLarge = true
        return .cancel
      }
      collected.status = http.statusCode
      collected.retryAfterSeconds = http.value(forHTTPHeaderField: "Retry-After").flatMap { Int64($0) }
      return .allow
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let overLimit = collected.withLock { collected in
      guard !collected.tooLarge, collected.body.count + data.count <= limit else {
        collected.tooLarge = true
        collected.body = Data()
        return true
      }
      collected.body.append(data)
      return false
    }
    if overLimit { dataTask.cancel() }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let (continuation, result) = collected.withLock { collected in
      let continuation = collected.continuation
      collected.continuation = nil
      let result: Result<LoopbackCoordinator.Answer, any Error>
      if collected.tooLarge {
        result = .failure(tooLarge)
      } else if let error {
        result = .failure(error)
      } else if let status = collected.status {
        result = .success((status, collected.body, collected.retryAfterSeconds))
      } else {
        result = .failure(URLError(.badServerResponse))
      }
      return (continuation, result)
    }
    continuation?.resume(with: result)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    // The redirect is the answer, whether or not its body follows.
    collected.withLock { $0.status = response.statusCode }
    return nil
  }
}

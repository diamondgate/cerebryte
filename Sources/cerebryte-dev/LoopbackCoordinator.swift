import CerebryteDeviceEnrollment
import Foundation
import Synchronization

/// **Development only.** A coordinator on this machine that `--send` hands a signed object to. Nothing reaches any
/// other host: the tool signs with keys that only a development fleet trusts, and talks to its own coordinator.
/// The address is checked as the worker checks its own, a loopback address literal, and the session is as the
/// worker's: it keeps nothing between requests, goes through no proxy, never follows a redirect and reads no
/// answer larger than any a coordinator sends, a piece at a time as it arrives.
struct LoopbackCoordinator {
  private static let signedObjectMediaType = "application/vnd.cerebryte.signed-object"
  /// Above the largest answer: a directory reply carries up to about 2 MiB of rosters and at most 64 KiB of
  /// prekey per node, base64-encoded in JSON.
  static let answerLimit = 16 << 20

  let url: URL
  private let configuration: URLSessionConfiguration

  /// - Parameter configuration: the base configuration, hardened before use.
  init(_ address: String, configuration: URLSessionConfiguration = .ephemeral) throws {
    do {
      url = try CoordinatorAddress(address).url
    } catch {
      throw DevelopmentFleetError.coordinatorNotLoopback(address)
    }
    self.configuration = Self.hardened(configuration)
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

  /// Sends `object` to `path` with `method`, POST or PUT, answering the status and body.
  func send(_ object: Data, to path: String, method: String = "POST") async throws -> (
    status: Int, body: Data
  ) {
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
    var body = Data()
    var tooLarge = false
    var continuation: CheckedContinuation<(status: Int, body: Data), any Error>?
  }

  private let limit: Int
  private let tooLarge: DevelopmentFleetError
  private let collected = Mutex(Collected())

  init(limit: Int, tooLarge: DevelopmentFleetError) {
    self.limit = limit
    self.tooLarge = tooLarge
  }

  func deliver(to continuation: CheckedContinuation<(status: Int, body: Data), any Error>) {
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
      let result: Result<(status: Int, body: Data), any Error>
      if collected.tooLarge {
        result = .failure(tooLarge)
      } else if let error {
        result = .failure(error)
      } else if let status = collected.status {
        result = .success((status, collected.body))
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

extension DevelopmentFleet {
  /// A coordinator's answer saved to `path`, read only up to the size a coordinator could send.
  static func readAnswer(at path: String) throws -> Data {
    guard let file = FileHandle(forReadingAtPath: path) else {
      throw DevelopmentFleetError.unreadable(path, errno: errno)
    }
    defer { try? file.close() }
    let contents = try file.read(upToCount: LoopbackCoordinator.answerLimit + 1) ?? Data()
    guard contents.count <= LoopbackCoordinator.answerLimit else {
      throw DevelopmentFleetError.answerTooLarge(path)
    }
    return contents
  }
}

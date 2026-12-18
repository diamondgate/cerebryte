import CerebryteWorker
import Foundation

/// **Development only.** A coordinator on this machine that `--send` hands a signed object to. Nothing reaches any
/// other host: the tool signs with keys that only a development fleet trusts, and talks to its own coordinator.
/// The address is checked as the worker checks its own, a loopback address literal, and the session is as the
/// worker's: it keeps nothing between requests, goes through no proxy, never follows a redirect and reads no
/// answer larger than any a coordinator sends.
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

  /// POSTs `object` to `path`, answering the status and body.
  func send(_ object: Data, to path: String) async throws -> (status: Int, body: Data) {
    let target = url.appending(path: path)
    var request = URLRequest(url: target)
    request.httpMethod = "POST"
    request.setValue(Self.signedObjectMediaType, forHTTPHeaderField: "Content-Type")
    request.httpBody = object
    let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    let tooLarge = DevelopmentFleetError.answerTooLarge(target.absoluteString)
    guard http.expectedContentLength <= Int64(Self.answerLimit) else { throw tooLarge }
    var body = Data()
    for try await byte in bytes {
      guard body.count < Self.answerLimit else { throw tooLarge }
      body.append(byte)
    }
    return (http.statusCode, body)
  }
}

/// A redirect is answered as it came, never followed: it could lead off this machine.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? { nil }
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

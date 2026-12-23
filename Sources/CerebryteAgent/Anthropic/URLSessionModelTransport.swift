#if os(macOS)
  import Foundation
  import Synchronization

  /// Sends requests with `URLSession` and reads each response's body as it arrives. Only `https` is sent, no
  /// redirect is followed, so the `authorization` header goes nowhere else, and the session keeps no cookies,
  /// cache or credentials.
  public struct URLSessionModelTransport: ModelTransport {
    /// How long a response may go without a byte. A stream can be quiet for a long time between events,
    /// and has no limit as a whole.
    static let idleTimeout: TimeInterval = 300

    private let session: Session

    public init() {
      self.init(protocolClasses: nil)
    }

    /// `protocolClasses` replace the system's, so a test can answer without a network.
    init(protocolClasses: [AnyClass]?) {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.httpCookieStorage = nil
      configuration.httpShouldSetCookies = false
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
      configuration.urlCredentialStorage = nil
      configuration.timeoutIntervalForRequest = Self.idleTimeout
      if let protocolClasses { configuration.protocolClasses = protocolClasses }
      session = Session(
        URLSession(configuration: configuration, delegate: RequestGuard(), delegateQueue: nil))
    }

    var configuration: URLSessionConfiguration { session.urlSession.configuration }

    public func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse {
      guard request.url.scheme?.lowercased() == "https" else {
        throw ProviderError.badRequest("the request URL is not https")
      }
      var urlRequest = URLRequest(
        url: request.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
        timeoutInterval: Self.idleTimeout)
      urlRequest.httpMethod = "POST"
      urlRequest.httpShouldHandleCookies = false
      urlRequest.httpBody = request.body
      for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }

      let bytes: URLSession.AsyncBytes
      let response: URLResponse
      let challenges = ChallengeRecord()
      do {
        (bytes, response) = try await session.urlSession.bytes(for: urlRequest, delegate: challenges)
      } catch {
        // The error is dropped, not passed on: what the session reports is its own business.
        throw Self.loadFailure(refused: challenges.refused, isCanceled: Task.isCancelled)
      }
      guard let http = response as? HTTPURLResponse else {
        bytes.task.cancel()
        throw ProviderError.unreachable
      }
      var headers: [String: String] = [:]
      for case (let name as String, let value as String) in http.allHeaderFields {
        headers[name.lowercased()] = value
      }
      let isSuccess = (200..<300).contains(http.statusCode)
      return HTTPStreamResponse(
        status: http.statusCode, headers: headers,
        lines: Self.lines(
          of: bytes,
          maxLineBytes: isSuccess ? ServerSentEventParser.maxBytes : HTTPStreamResponse.maxErrorBodyBytes))
    }

    /// What a load that failed ends the request with. A refused 401 challenge comes first, though the caller
    /// canceled meanwhile: the API refused the credential, and that must be reported.
    static func loadFailure(refused: ChallengeRecord.Refusal?, isCanceled: Bool) -> any Error {
      if refused?.status == 401 { return FinalProviderError(.unauthorized, status: 401) }
      if isCanceled { return CancellationError() }
      // A canceled challenge ends the request, and would end it again.
      if refused != nil { return FinalProviderError(.unreachable) }
      // A session that cancels its own task, which the caller did not, could not reach the API.
      return ProviderError.unreachable
    }

    /// The body's lines, read in a task of their own. Ending the stream, by finishing or canceling the read,
    /// cancels the request.
    private static func lines(
      of bytes: URLSession.AsyncBytes, maxLineBytes: Int
    ) -> AsyncThrowingStream<String, any Error> {
      let dataTask = bytes.task
      return AsyncThrowingStream { continuation in
        let reader = Task {
          var splitter = LineSplitter(maxLineBytes: maxLineBytes)
          do {
            for try await byte in bytes {
              if let line = try splitter.take(byte) { continuation.yield(line) }
            }
            if let line = try splitter.finish() { continuation.yield(line) }
            continuation.finish()
          } catch {
            continuation.finish(throwing: error)
          }
        }
        continuation.onTermination = { _ in
          reader.cancel()
          dataTask.cancel()
        }
      }
    }
  }

  /// Holds the session for as long as a transport that uses it, then lets it finish its tasks and go.
  private final class Session: Sendable {
    let urlSession: URLSession

    init(_ urlSession: URLSession) {
      self.urlSession = urlSession
    }

    deinit { urlSession.finishTasksAndInvalidate() }
  }

  /// The challenge that ended one request, kept with the request as its task's own delegate. It answers no
  /// delegate call itself, so every one reaches the session's ``RequestGuard``.
  final class ChallengeRecord: NSObject, URLSessionTaskDelegate, Sendable {
    struct Refusal: Equatable {
      /// The status of the response that asked; nil for a challenge without one, such as a client certificate
      /// that a server asks for.
      var status: Int?
    }

    private let refusal = Mutex<Refusal?>(nil)

    var refused: Refusal? { refusal.withLock { $0 } }

    func refuse(status: Int?) { refusal.withLock { $0 = Refusal(status: status) } }
  }

  /// Refuses every redirect, so that the request and its credential are only ever sent where they were meant
  /// to go. The redirect's own response is then the answer. Of the challenges, only the server's certificate
  /// is checked, the system's way. Every other one is canceled, the one answer under which the system sends
  /// no credential at all, whether stored, proposed or its own, such as Kerberos, NTLM or a client
  /// certificate. That ends the request, so the status of the response that asked is recorded for it.
  final class RequestGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
      _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest
    ) async -> URLRequest? {
      nil
    }

    func urlSession(
      _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
      guard challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust else {
        return (.performDefaultHandling, nil)
      }
      (task.delegate as? ChallengeRecord)?.refuse(
        status: (challenge.failureResponse as? HTTPURLResponse)?.statusCode)
      return (.cancelAuthenticationChallenge, nil)
    }
  }
#endif

import Foundation
import Synchronization

/// What carries a provider request to the provider and its reply back: URLSession in the gateway, a fake in tests.
public protocol UpstreamTransport: Sendable {
  /// Sends `request` once, answering once the provider's status and headers have come; throws when none came. The
  /// body is let go once more than `maximumBytes` of it came, and ends with ``UpstreamTransportError/replyTooLarge``
  /// after the chunk that went past.
  func send(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply
}

/// A provider's reply as it arrives: its status and headers, then its body in chunks, as received.
public struct UpstreamReply: Sendable {
  public let status: Int
  /// Every header the provider sent, by its lowercase name.
  public let headers: [String: String]
  public let body: AsyncThrowingStream<Data, any Error>
  /// Lets the reply go: the transport stops reading it.
  public let cancel: @Sendable () -> Void

  public init(
    status: Int, headers: [String: String], body: AsyncThrowingStream<Data, any Error>,
    cancel: @escaping @Sendable () -> Void
  ) {
    self.status = status
    self.headers = headers
    self.body = body
    self.cancel = cancel
  }
}

/// Why the transport sent nothing.
enum UpstreamTransportError: Error, Equatable {
  /// A request to anything but an `https` URL.
  case notHTTPS
  /// An answer that was not HTTP.
  case notHTTP
  /// The body went past the most the gateway keeps, and was let go.
  case replyTooLarge
}

/// The gateway's transport to the provider: one URLSession, HTTPS only, under the system's default trust, keeping
/// nothing between requests. Its configuration is ephemeral, with no cookies, no cache and no credential storage,
/// and its delegates follow no redirect and answer no authentication challenge but the server's trust, which they
/// leave to the system. A redirect's own answer is the reply.
final class URLSessionUpstreamTransport: UpstreamTransport {
  private let session: URLSession

  /// - Parameter configuration: ``configuration``, but in tests, which add a protocol of their own to it.
  init(configuration: URLSessionConfiguration = configuration) {
    session = URLSession(configuration: configuration, delegate: RefusingDelegate(), delegateQueue: nil)
  }

  deinit { session.invalidateAndCancel() }

  /// Ephemeral, with no cookie, cache or credential storage, no proxy, whatever the system's settings, nothing
  /// sent but what each request carries, and TLS 1.2 at least.
  static var configuration: URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    configuration.urlCredentialStorage = nil
    configuration.httpAdditionalHeaders = nil
    configuration.connectionProxyDictionary = [:]
    configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
    return configuration
  }

  func send(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply {
    guard request.url?.scheme == "https" else { throw UpstreamTransportError.notHTTPS }
    let task = session.dataTask(with: request)
    let delegate = ReplyDelegate(task: task, maximumBytes: maximumBytes)
    task.delegate = delegate
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in delegate.start(answering: continuation) }
    } onCancel: {
      task.cancel()
    }
  }
}

/// What both delegates answer: no redirect is followed, and every authentication challenge but the server's trust
/// is answered by offering nothing for its protection space, so its 401 comes through as the reply, as the 401 rule
/// needs (docs/spec/gateway.md, "The provider"); canceling it would fail the request with no status. With no
/// credential storage there is nothing to offer in any case. The server's trust is left to the system's default
/// evaluation, since HTTPS cannot work without it.
enum UpstreamRefusals {
  static func redirect(_ completionHandler: @Sendable (URLRequest?) -> Void) { completionHandler(nil) }

  static func challenge(
    _ challenge: URLAuthenticationChallenge,
    _ completionHandler: @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
    completionHandler(serverTrust ? .performDefaultHandling : .rejectProtectionSpace, nil)
  }
}

/// The session's delegate: it refuses redirects and challenges, for any task without a delegate of its own.
final class RefusingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    UpstreamRefusals.redirect(completionHandler)
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    UpstreamRefusals.challenge(challenge, completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    UpstreamRefusals.challenge(challenge, completionHandler)
  }
}

/// One request's delegate: it refuses as ``RefusingDelegate`` does, answers the head once it comes, and streams the
/// body as it arrives, letting the task go once more than `maximumBytes` came, so the stream never holds more than
/// that and the one chunk past it, whoever reads it.
final class ReplyDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private let task: URLSessionDataTask
  private let maximumBytes: Int
  private let received = Mutex(0)
  private let body: AsyncThrowingStream<Data, any Error>
  private let chunks: AsyncThrowingStream<Data, any Error>.Continuation
  /// Waiting for the head, until it comes or the task ends.
  private let head = Mutex<CheckedContinuation<UpstreamReply, any Error>?>(nil)

  init(task: URLSessionDataTask, maximumBytes: Int) {
    self.task = task
    self.maximumBytes = maximumBytes
    (body, chunks) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
    chunks.onTermination = { [task] _ in task.cancel() }
  }

  /// Starts the task, answering `continuation` once the head comes or the task fails first.
  func start(answering continuation: CheckedContinuation<UpstreamReply, any Error>) {
    head.withLock { $0 = continuation }
    task.resume()
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let response = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      answer(.failure(UpstreamTransportError.notHTTP))
      return
    }
    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      guard let name = name as? String, let value = value as? String else { continue }
      headers[name.lowercased()] = value
    }
    let task = task
    completionHandler(.allow)
    answer(
      .success(
        UpstreamReply(status: response.statusCode, headers: headers, body: body, cancel: { task.cancel() })))
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let past = received.withLock { received in
      received += data.count
      return received > maximumBytes
    }
    chunks.yield(data)
    if past {
      task.cancel()
      chunks.finish(throwing: UpstreamTransportError.replyTooLarge)
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    answer(.failure(error ?? UpstreamTransportError.notHTTP))
    if let error { chunks.finish(throwing: error) } else { chunks.finish() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    UpstreamRefusals.redirect(completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    UpstreamRefusals.challenge(challenge, completionHandler)
  }

  /// Answers the head's wait, once; later answers are dropped.
  private func answer(_ result: Result<UpstreamReply, any Error>) {
    head.withLock { $0.take() }?.resume(with: result)
  }
}

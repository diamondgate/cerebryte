import Foundation
import Synchronization

/// What carries a provider request to the provider and its reply back: URLSession in the gateway, a fake in tests.
public protocol UpstreamTransport: Sendable {
  /// Sends `request` once, answering once the provider's status and headers have come; throws when none came,
  /// ``UpstreamTransportError/notSent`` only when it knows no byte of the request was sent. The body is let go once
  /// more than `maximumBytes` of it came, and ends with ``UpstreamTransportError/replyTooLarge`` after the chunk that
  /// went past.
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
  /// No head came, and no byte of the request was sent, so it cannot have reached the provider.
  case notSent
}

/// The gateway's transport to the provider: one URLSession, HTTPS only, under the system's default trust, keeping
/// nothing between requests. Its configuration is ephemeral, with no cookies, no cache and no credential storage,
/// and bounds each request in time; its delegates follow no redirect and answer no authentication challenge but the
/// server's trust, which they leave to the system. A redirect's own answer is the reply.
final class URLSessionUpstreamTransport: UpstreamTransport {
  let session: URLSession

  /// - Parameter configuration: ``configuration(_:)``, but in tests, which add a protocol of their own to it.
  init(configuration: URLSessionConfiguration = configuration()) {
    session = URLSession(configuration: configuration, delegate: RefusingDelegate(), delegateQueue: nil)
  }

  deinit { session.invalidateAndCancel() }

  /// Ephemeral, with no cookie, cache or credential storage, no proxy, whatever the system's settings, nothing
  /// sent but what each request carries, and TLS 1.2 at least. A request takes at most `settings`'
  /// `model_request_max_seconds` whole, and waits at most its `model_request_idle_seconds` for each next byte: past
  /// either, it fails as timed out, before its head or partway through its reply.
  static func configuration(_ settings: GatewaySettings = GatewaySettings()) -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForResource = TimeInterval(settings.modelRequestMaxSeconds)
    configuration.timeoutIntervalForRequest = TimeInterval(settings.modelRequestIdleSeconds)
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
    return try await transfer(request, atMost: maximumBytes)
  }

  /// Sends `request` once, by whatever scheme it names: ``send(_:atMost:)`` once it is checked to be HTTPS, and
  /// tests, to a server of their own.
  func transfer(_ request: URLRequest, atMost maximumBytes: Int) async throws -> UpstreamReply {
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
/// is canceled, so the request is sent once and never again with a credential or without one: declining the
/// challenge's protection space instead makes the system send the request again, body and credential header with
/// it. A request's own delegate answers its head from the challenge's failed response first, so a 401 that asks
/// for a credential still comes through as a 401, as the 401 rule needs (docs/spec/gateway.md, "The provider").
/// The server's trust is left to the system's default evaluation, since HTTPS cannot work without it.
enum UpstreamRefusals {
  static func redirect(_ completionHandler: @Sendable (URLRequest?) -> Void) { completionHandler(nil) }

  static func challenge(
    _ challenge: URLAuthenticationChallenge,
    _ completionHandler: @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let serverTrust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
    completionHandler(serverTrust ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
  }
}

/// The session's delegate: it refuses redirects and challenges, for any task without a delegate of its own. It
/// has no handler of the session's own challenges, so those too, NTLM's and Negotiate's among them, go to the
/// task's delegate, which answers the head from them.
final class RefusingDelegate: NSObject, URLSessionTaskDelegate, Sendable {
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
}

/// One request's delegate: it refuses as ``RefusingDelegate`` does, answers the head once it comes, and streams the
/// body as it arrives, letting the task go once more than `maximumBytes` came, so the stream never holds more than
/// that and the one chunk past it, whoever reads it. A task that fails before its head is answered
/// ``UpstreamTransportError/notSent`` only when the task's metrics, which come before its end, show that none of its
/// transactions sent a byte of the request's head or body, and the task counts no body byte sent: a connection that
/// could not be made, or whose TLS failed. With no metrics, the request may have been sent.
final class ReplyDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private let task: URLSessionDataTask
  private let maximumBytes: Int
  private let received = Mutex(0)
  private let body: AsyncThrowingStream<Data, any Error>
  private let chunks: AsyncThrowingStream<Data, any Error>.Continuation
  /// Waiting for the head, until it comes or the task ends.
  private let head = Mutex<CheckedContinuation<UpstreamReply, any Error>?>(nil)
  /// Whether the task's metrics show a byte of the request sent; nil until they come.
  private let sent = Mutex<Bool?>(nil)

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
    completionHandler(.allow)
    answer(.success(reply(to: response)))
  }

  /// The reply whose head is `response`'s and whose body is the task's.
  private func reply(to response: HTTPURLResponse) -> UpstreamReply {
    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      guard let name = name as? String, let value = value as? String else { continue }
      headers[name.lowercased()] = value
    }
    let task = task
    return UpstreamReply(status: response.statusCode, headers: headers, body: body, cancel: { task.cancel() })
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

  /// Whether a task sent no byte of its request: only when its metrics came and show none sent, and it counts no body
  /// byte sent. With no metrics, it may have sent some.
  static func sentNothing(metricsShowSent: Bool?, bodyBytesSent: Int64) -> Bool {
    metricsShowSent == false && bodyBytesSent == 0
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    let any = metrics.transactionMetrics.contains {
      $0.countOfRequestHeaderBytesSent > 0 || $0.countOfRequestBodyBytesSent > 0
    }
    sent.withLock { $0 = any }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
    let unsent = Self.sentNothing(metricsShowSent: sent.withLock { $0 }, bodyBytesSent: task.countOfBytesSent)
    answer(.failure(unsent ? UpstreamTransportError.notSent : error ?? UpstreamTransportError.notHTTP))
    if let error { chunks.finish(throwing: error) } else { chunks.finish() }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    UpstreamRefusals.redirect(completionHandler)
  }

  /// A challenge for a credential comes with the response that asked for it: that is the reply, with its head and
  /// no body, since the challenge is canceled and the response's body is never read.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust,
      let response = challenge.failureResponse as? HTTPURLResponse
    {
      answer(.success(reply(to: response)))
      chunks.finish()
    }
    UpstreamRefusals.challenge(challenge, completionHandler)
  }

  /// Answers the head's wait, once; later answers are dropped.
  private func answer(_ result: Result<UpstreamReply, any Error>) {
    head.withLock { $0.take() }?.resume(with: result)
  }
}

import CerebryteMetrics
import CerebryteSessionServer
import Foundation
import Logging
import Synchronization

/// Sends checked provider requests to the provider, each once, never retried, and streams each reply into its log
/// as it arrives (docs/spec/gateway.md, "The provider"). Where a request goes is fixed by its dialect, never by the
/// routes file or the request. It holds the credential its source gave, and never sends a value the provider
/// refused: on a 401 it reads the source once more, and a value that comes back the same is held refused until the
/// gateway stops, and raises `model_credential_refused`.
public final class UpstreamClient: Sendable {
  private let transport: any UpstreamTransport
  private let credentials: any CredentialSource
  private let alerts: AlertSink
  private let logger: Logger
  private let held: Mutex<Held>

  private struct Held {
    /// The value requests are sent with.
    var current: ModelCredential
    /// Each value the provider refused that the source gave back the same: never sent again.
    var refused: [ModelCredential] = []
    /// Set by ``UpstreamClient/close()``: every value is zeroed, and nothing is sent.
    var closed = false

    func isRefused(_ credential: ModelCredential) -> Bool {
      refused.contains { $0.isSameValue(as: credential) }
    }
  }

  /// Reads the credential from `credentials`: a gateway with none does not start.
  public convenience init(
    credentials: any CredentialSource, alerts: AlertSink, logger: Logger
  ) throws(CredentialReadError) {
    try self.init(
      transport: URLSessionUpstreamTransport(), credentials: credentials, alerts: alerts, logger: logger)
  }

  init(
    transport: any UpstreamTransport, credentials: any CredentialSource, alerts: AlertSink, logger: Logger
  ) throws(CredentialReadError) {
    self.transport = transport
    self.credentials = credentials
    self.alerts = alerts
    self.logger = logger
    held = Mutex(Held(current: try credentials.read()))
  }

  /// Sends `request` once and streams its reply into `log` until it ends. A 401 is never given to the log: the
  /// request ends `credential_refused`, with no status and nothing of the provider's answer.
  public func send(_ request: ProviderRequest, into log: ModelReplyLog) async {
    let (credential, closed) = held.withLock { ($0.isRefused($0.current) ? nil : $0.current, $0.closed) }
    guard !closed else {
      log.end(.shutdown)
      return
    }
    guard let credential, let upstream = Self.upstreamRequest(request, credential: credential) else {
      log.end(.credentialRefused)
      return
    }
    let reply: UpstreamReply
    do {
      reply = try await transport.send(upstream)
    } catch {
      log.end(Task.isCancelled ? .canceled : .upstreamUnreachable)
      return
    }
    guard reply.status != 401 else {
      reply.cancel()
      refused(credential)
      log.end(.credentialRefused)
      return
    }
    log.record(UpstreamHead(status: reply.status, headers: reply.headers))
    do {
      for try await chunk in reply.body {
        guard log.append(chunk) else {
          reply.cancel()
          return
        }
      }
    } catch {
      reply.cancel()
      log.end(Task.isCancelled ? .canceled : .upstreamCut)
      return
    }
    // A stream stops, rather than throws, when its reader is canceled.
    if Task.isCancelled {
      reply.cancel()
      log.end(.canceled)
    } else {
      log.end(.completed)
    }
  }

  /// Zeroes every credential held, as the gateway stops: a request sent after ends `shutdown`, and nothing reaches
  /// the provider.
  public func close() {
    held.withLock { held in
      held.closed = true
      held.current.clear()
      for credential in held.refused { credential.clear() }
    }
  }

  /// The provider refused `credential`: the source is read once more. A value that differs is sent from the next
  /// request on; one that is the same, or none, leaves `credential` refused for good.
  private func refused(_ credential: ModelCredential) {
    let fresh = try? credentials.read()
    let changed = fresh.map { !$0.isSameValue(as: credential) } ?? false
    let newlyRefused = held.withLock { held -> Bool in
      if let fresh, changed {
        if held.current.isSameValue(as: credential) { held.current = fresh }
        return false
      }
      guard !held.isRefused(credential) else { return false }
      held.refused.append(credential)
      return true
    }
    if changed {
      logger.info("model_credential_changed")
    } else {
      fresh?.clear()
      if newlyRefused {
        alerts.raise(.modelCredentialRefused, ["reread": fresh == nil ? "unreadable" : "same"])
      }
    }
  }

  /// The request to the provider: the body exactly as received, to the dialect's one destination, with the
  /// credential, the version, the betas when there are any, and the body's type, and nothing kept or reused.
  static func upstreamRequest(_ request: ProviderRequest, credential: ModelCredential) -> URLRequest? {
    guard let destination = request.route.dialect.destination else { return nil }
    var upstream = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
    upstream.httpMethod = "POST"
    upstream.httpShouldHandleCookies = false
    upstream.httpBody = request.body
    upstream.setValue(credential.headerValue, forHTTPHeaderField: "x-api-key")
    upstream.setValue(request.version, forHTTPHeaderField: "anthropic-version")
    if !request.betas.isEmpty {
      upstream.setValue(request.betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
    }
    upstream.setValue("application/json", forHTTPHeaderField: "content-type")
    return upstream
  }
}

extension ModelDialect {
  /// Where the dialect's requests go: fixed here, never by the routes file or a request.
  var destination: URL? {
    switch self {
    case .anthropicMessages: URL(string: "https://api.anthropic.com/v1/messages")
    }
  }
}

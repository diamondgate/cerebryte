import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// The URLSession transport (docs/spec/gateway.md, "The provider"): its delegates are driven directly, so nothing
// reaches a network.

/// What a delegate answered.
private final class Answered<Value: Sendable>: Sendable {
  private let value = Mutex<Value?>(nil)
  var answer: Value? { value.withLock { $0 } }
  func set(_ answer: Value) { value.withLock { $0 = answer } }
}

private final class Sender: NSObject, URLAuthenticationChallengeSender {
  func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
  func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
  func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private func challenge(_ method: String) -> URLAuthenticationChallenge {
  URLAuthenticationChallenge(
    protectionSpace: URLProtectionSpace(
      host: "api.anthropic.com", port: 443, protocol: "https", realm: nil, authenticationMethod: method),
    proposedCredential: nil, previousFailureCount: 0, failureResponse: nil, error: nil, sender: Sender())
}

/// The session's delegate and a request's, each with a task of the transport's own session that never runs.
private func delegates() throws -> (URLSession, URLSessionDataTask, [any URLSessionTaskDelegate]) {
  let session = URLSession(configuration: URLSessionUpstreamTransport.configuration)
  let url = try #require(ModelDialect.anthropicMessages.destination)
  let task = session.dataTask(with: url)
  return (session, task, [RefusingDelegate(), ReplyDelegate(task: task)])
}

/// No redirect is followed: each delegate answers a redirect with no request, so its answer is the reply.
@Test(.timeLimit(.minutes(1)), arguments: [301, 302, 303, 307, 308])
func aRedirectIsNotFollowed(status: Int) throws {
  let (session, task, all) = try delegates()
  defer { session.invalidateAndCancel() }
  let from = try #require(ModelDialect.anthropicMessages.destination)
  let to = try #require(URL(string: "https://example.com/v1/messages"))
  let response = try #require(
    HTTPURLResponse(
      url: from, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["location": "\(to)"]))
  for delegate in all {
    let answered = Answered<URLRequest?>()
    delegate.urlSession?(
      session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: to)
    ) { answered.set($0) }
    let answer = try #require(answered.answer, "\(delegate) did not answer")
    #expect(answer == nil, "\(delegate)")
  }
}

/// Every authentication challenge is canceled, but the server's trust, which the system's default evaluation
/// decides.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (NSURLAuthenticationMethodHTTPBasic, URLSession.AuthChallengeDisposition.cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodHTTPDigest, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodNTLM, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodNegotiate, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodClientCertificate, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodHTMLForm, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodDefault, .cancelAuthenticationChallenge),
    (NSURLAuthenticationMethodServerTrust, .performDefaultHandling),
  ])
func everyChallengeIsCanceledButTheServersTrust(
  method: String, disposition: URLSession.AuthChallengeDisposition
) throws {
  let (session, task, all) = try delegates()
  defer { session.invalidateAndCancel() }
  for delegate in all {
    let atTask = Answered<URLSession.AuthChallengeDisposition>()
    let credential = Answered<Bool>()
    delegate.urlSession?(session, task: task, didReceive: challenge(method)) {
      atTask.set($0)
      credential.set($1 != nil)
    }
    #expect(atTask.answer == disposition, "\(delegate)")
    #expect(credential.answer == false, "\(delegate)")
  }
  let atSession = Answered<URLSession.AuthChallengeDisposition>()
  RefusingDelegate().urlSession(session, didReceive: challenge(method)) { disposition, _ in
    atSession.set(disposition)
  }
  #expect(atSession.answer == disposition)
}

/// The session keeps nothing between requests: no cookies, no cache, no credential storage, no header of its own.
@Test(.timeLimit(.minutes(1))) func theSessionKeepsNothing() {
  let configuration = URLSessionUpstreamTransport.configuration
  #expect(configuration.httpCookieStorage == nil)
  #expect(configuration.httpCookieAcceptPolicy == .never)
  #expect(!configuration.httpShouldSetCookies)
  #expect(configuration.urlCache == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalAndRemoteCacheData)
  #expect(configuration.urlCredentialStorage == nil)
  #expect(configuration.httpAdditionalHeaders == nil)
  #expect(configuration.tlsMinimumSupportedProtocolVersion == .TLSv12)
}

/// Only HTTPS is sent: any other scheme is refused before anything leaves the process.
@Test(.timeLimit(.minutes(1)), arguments: ["http://api.anthropic.com/v1/messages", "file:///etc/hosts"])
func onlyHTTPSIsSent(address: String) async throws {
  let url = try #require(URL(string: address))
  await #expect(throws: UpstreamTransportError.notHTTPS) {
    try await URLSessionUpstreamTransport().send(URLRequest(url: url))
  }
}

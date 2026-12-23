import CerebryteDeviceEnrollment
import CerebryteJobs
import Foundation
import Logging
import Testing

@testable import CerebryteWorker

private let signedObjectMediaType = "application/vnd.cerebryte.signed-object"
private let jobID = String(repeating: "ab", count: 32)

/// The transport over a stub coordinator, through the URL loading system.
private func makeTransport(
  _ stub: StubCoordinator, logger: Logger = Logger(label: "test") { _ in SwiftLogNoOpLogHandler() }
) throws -> HTTPCoordinatorTransport {
  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [StubURLProtocol.self]
  return HTTPCoordinatorTransport(
    address: try CoordinatorAddress(stub.address), configuration: configuration,
    claimWaitMaximumSeconds: WorkerLimits.standard.claimWaitMaximumSeconds, logger: logger)
}

private func json(_ object: Any) throws -> Data { try JSONSerialization.data(withJSONObject: object) }

/// A `Job` as the coordinator answers a start or a result; the worker reads nothing from it.
private func job() throws -> Data {
  try json([
    "job_id": jobID, "state": "running", "state_reason": "started", "job_class": "cerebryte.diagnostic",
    "band": "batch", "node_labels": [String](),
    "resources": ["memory_bytes": 1 << 30, "cpu_millis": 0, "gpus": 0, "macos_vm_slots": 0],
    "retry_safety": "idempotent", "max_runtime_seconds": 60, "submitter": "laptop", "issued_at": 1,
    "expires_at": 2, "submitted_at": 1, "not_before": 1, "infrastructure_retries": 0, "attempts": [Any](),
    "history": [Any](),
  ])
}

/// Each request is POSTed as its signed object's exact bytes, to its operation's path.
@Test(.timeLimit(.minutes(1))) func requestsArePostedAsTheirSignedBytes() async throws {
  let stub = StubCoordinator([
    "/attempts/claim": .init(status: 204),
    "/jobs/\(jobID)/attempts/2/start": .init(status: 200, body: try job()),
    "/jobs/\(jobID)/attempts/2/result": .init(status: 200, body: try job()),
  ])
  let transport = try makeTransport(stub)
  let reference = AttemptReference(jobID: jobID, attempt: 2)
  #expect(await transport.send(.claim(Data("claim".utf8))) == .noOffer)
  #expect(await transport.send(.start(Data("start".utf8), reference)) == .accepted)
  #expect(await transport.send(.result(Data("result".utf8), reference)) == .accepted)
  let requests = stub.requests
  #expect(requests.map(\.method) == ["POST", "POST", "POST"])
  #expect(
    requests.map(\.path) == [
      "/attempts/claim", "/jobs/\(jobID)/attempts/2/start", "/jobs/\(jobID)/attempts/2/result",
    ])
  #expect(requests.map(\.contentType) == Array(repeating: signedObjectMediaType, count: 3))
  #expect(requests.map(\.body) == ["claim", "start", "result"].map { Data($0.utf8) })
}

@Test(.timeLimit(.minutes(1))) func aHeartbeatReplyIsReadInFull() async throws {
  let cancel = Data("cancel".utf8)
  let roster = Data("roster".utf8)
  let checkpoint = Data("checkpoint".utf8)
  let reset = Data("reset".utf8)
  let stub = StubCoordinator([
    "/nodes/heartbeat": .init(
      status: 200,
      body: try json([
        "attempts": [
          ["job_id": jobID, "attempt": 1, "status": "started"],
          ["job_id": jobID, "attempt": 2, "status": "withdrawn"],
          [
            "job_id": jobID, "attempt": 3, "status": "stop", "reason": "canceled",
            "cancel_object": cancel.base64EncodedString(),
          ],
          ["job_id": jobID, "attempt": 4, "status": "stop", "reason": "superseded"],
        ],
        "maximum_claim_wait_seconds": 20, "rosters": [roster.base64EncodedString()], "roster_version": 2,
        "roster_checkpoint": checkpoint.base64EncodedString(), "clock_reset": reset.base64EncodedString(),
        "clock": [
          "received_at_milliseconds": 1_800_000_000_010, "replied_at_milliseconds": 1_800_000_000_013,
        ],
        "clock_standing": [
          "standing": "refused", "offset_milliseconds": -6_000, "bound_milliseconds": 18,
          "warn_milliseconds": 1_000, "refuse_milliseconds": 5_000,
        ],
      ]))
  ])
  let answer = await (try makeTransport(stub)).send(.heartbeat(Data("heartbeat".utf8)))
  let reference = { AttemptReference(jobID: jobID, attempt: $0) }
  #expect(
    answer
      == .heartbeat(
        HeartbeatReply(
          attempts: [
            AttemptAnswer(reference: reference(1), status: .started),
            AttemptAnswer(reference: reference(2), status: .withdrawn),
            AttemptAnswer(reference: reference(3), status: .stop(.canceled, cancel: cancel)),
            AttemptAnswer(reference: reference(4), status: .stop(.superseded, cancel: nil)),
          ],
          maximumClaimWaitSeconds: 20,
          rosters: DeliveredRosters(rosters: [roster], rosterVersion: 2, checkpoint: checkpoint),
          clockReset: reset,
          clock: CoordinatorTimes(receivedAt: 1_800_000_000_010, repliedAt: 1_800_000_000_013),
          clockStanding: ReportedClockStanding(
            standing: .refused, offsetMilliseconds: -6_000, boundMilliseconds: 18, warnMilliseconds: 1_000,
            refuseMilliseconds: 5_000))))
  #expect(stub.requests.map(\.path) == ["/nodes/heartbeat"])
}

@Test(.timeLimit(.minutes(1))) func anOfferIsReadAsItsSignedSpec() async throws {
  let spec = Data("spec".utf8)
  let stub = StubCoordinator([
    "/attempts/claim": .init(
      status: 200,
      body: try json([
        "job_id": jobID, "attempt": 1, "job_spec": spec.base64EncodedString(),
        "offer_expires_at": 1_800_000_060,
      ]))
  ])
  #expect(
    await (try makeTransport(stub)).send(.claim(Data("claim".utf8)))
      == .offer(Offer(jobID: jobID, attempt: 1, jobSpec: spec, offerExpiresAt: 1_800_000_060)))
}

/// A refusal keeps its status, reason and `Retry-After`; one for a heartbeat refused after its signatures
/// verified keeps the rosters, the clock reset and the coordinator's times it carries.
@Test(.timeLimit(.minutes(1))) func aRefusalIsReadAsAProblem() async throws {
  let roster = Data("roster".utf8)
  let reset = Data("reset".utf8)
  let stub = StubCoordinator([
    "/attempts/claim": .init(
      status: 503, headers: ["Content-Type": "application/json", "Retry-After": "5"],
      body: try json(["reason": "store_unavailable"])),
    "/nodes/heartbeat": .init(
      status: 409,
      body: try json([
        "reason": "roster_changed", "detail": "checked under 1, current 2",
        "rosters": [roster.base64EncodedString()], "roster_version": 2,
        "clock_reset": reset.base64EncodedString(),
        "clock": ["received_at_milliseconds": 5, "replied_at_milliseconds": 6],
      ])),
    "/jobs/\(jobID)/attempts/1/start": .init(status: 403, body: try json(["reason": "out_of_scope"])),
  ])
  let transport = try makeTransport(stub)
  #expect(
    await transport.send(.claim(Data()))
      == .refused(CoordinatorProblem(status: 503, reason: "store_unavailable", retryAfterSeconds: 5)))
  #expect(
    await transport.send(.heartbeat(Data()))
      == .refused(
        CoordinatorProblem(
          status: 409, reason: "roster_changed",
          rosters: DeliveredRosters(rosters: [roster], rosterVersion: 2, checkpoint: nil), clockReset: reset,
          clock: CoordinatorTimes(receivedAt: 5, repliedAt: 6)))
  )
  #expect(
    await transport.send(.start(Data(), AttemptReference(jobID: jobID, attempt: 1)))
      == .refused(CoordinatorProblem(status: 403, reason: "out_of_scope")))
}

/// No answer, or one the API does not define, is no answer at all: the engine sends again after a back-off.
@Test(.timeLimit(.minutes(1))) func anythingButAnAnswerTheAPIDefinesIsUnreachable() async throws {
  let stub = StubCoordinator([
    "/nodes/heartbeat": .init(status: 200, body: Data("{".utf8)),
    "/attempts/claim": .init(status: 200, headers: ["Content-Type": "text/plain"], body: Data("offer".utf8)),
    "/jobs/\(jobID)/attempts/1/start": .init(status: 302, body: try json(["reason": "found"])),
    "/jobs/\(jobID)/attempts/1/result": .init(status: 502, headers: [:], body: Data("bad gateway".utf8)),
  ])
  let transport = try makeTransport(stub)
  let reference = AttemptReference(jobID: jobID, attempt: 1)
  #expect(await transport.send(.heartbeat(Data())) == .unreachable)
  #expect(await transport.send(.claim(Data())) == .unreachable)
  #expect(await transport.send(.start(Data(), reference)) == .unreachable)
  #expect(await transport.send(.result(Data(), reference)) == .unreachable)
}

/// A connection that was never made sent nothing; one that failed after it may have.
@Test(.timeLimit(.minutes(1))) func aConnectionNeverMadeIsNotSent() async throws {
  // Nothing listening.
  let silent = try makeTransport(StubCoordinator())
  #expect(await silent.send(.heartbeat(Data())) == .notSent)
  #expect(await silent.send(.claim(Data())) == .notSent)

  let configuration = URLSessionConfiguration.ephemeral
  configuration.protocolClasses = [LostConnectionURLProtocol.self]
  let lost = HTTPCoordinatorTransport(
    address: try CoordinatorAddress("http://127.0.0.1:23732"), configuration: configuration,
    claimWaitMaximumSeconds: WorkerLimits.standard.claimWaitMaximumSeconds)
  #expect(await lost.send(.heartbeat(Data())) == .unreachable)
}

private final class LostConnectionURLProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
  }
  override func stopLoading() {}
}

/// The first request failure of an outage is a warning, with its error; the rest are debug until the coordinator
/// answers anything again.
@Test(.timeLimit(.minutes(1))) func theFirstFailureOfEachOutageIsAWarning() async throws {
  let stub = StubCoordinator([
    "/attempts/claim": .init(status: 403, body: try json(["reason": "out_of_scope"]))
  ])
  let log = CapturedLog()
  let transport = try makeTransport(stub, logger: log.logger)
  #expect(await transport.send(.heartbeat(Data())) == .notSent)
  #expect(await transport.send(.heartbeat(Data())) == .notSent)
  #expect(
    await transport.send(.claim(Data())) == .refused(CoordinatorProblem(status: 403, reason: "out_of_scope")))
  #expect(await transport.send(.heartbeat(Data())) == .notSent)
  let failures = log.entries("coordinator_request_failed")
  #expect(failures.map(\.level) == [.warning, .debug, .warning])
  #expect(failures.allSatisfy { $0.metadata["error"] != nil })
}

/// A stop with no reason, a negative roster version or an unknown status is a malformed reply.
@Test(.timeLimit(.minutes(1)), arguments: ["stop", "paused"])
func aMalformedHeartbeatReplyIsUnreachable(status: String) async throws {
  let stub = StubCoordinator([
    "/nodes/heartbeat": .init(
      status: 200,
      body: try json([
        "attempts": [["job_id": jobID, "attempt": 1, "status": status]], "maximum_claim_wait_seconds": 20,
        "rosters": [String](), "roster_version": 1,
      ]))
  ])
  #expect(await (try makeTransport(stub)).send(.heartbeat(Data())) == .unreachable)
  stub.reply(
    to: "/nodes/heartbeat",
    with: .init(
      status: 200,
      body: try json([
        "attempts": [Any](), "maximum_claim_wait_seconds": 20, "rosters": [String](), "roster_version": -1,
      ])))
  #expect(await (try makeTransport(stub)).send(.heartbeat(Data())) == .unreachable)
}

/// A redirect is never followed: it could lead off the worker's host. Against a real server: a stub of the URL
/// loading system that redirects never completes on some macOS releases once the redirect is refused.
@Test(.timeLimit(.minutes(1))) func aRedirectIsNotFollowed() async throws {
  let server = RedirectingServer()
  try await server.serving(from: "/attempts/claim", to: "/elsewhere") { address in
    let transport = HTTPCoordinatorTransport(
      address: try CoordinatorAddress(address), configuration: .ephemeral,
      claimWaitMaximumSeconds: WorkerLimits.standard.claimWaitMaximumSeconds,
      logger: Logger(label: "test") { _ in SwiftLogNoOpLogHandler() })
    #expect(await transport.send(.claim(Data("claim".utf8))) == .unreachable)
  }
  #expect(server.requests == ["/attempts/claim"])
}

/// A reply larger than any the API sends is cut off, not read into memory.
@Test(.timeLimit(.minutes(1))) func anOversizedReplyIsUnreachable() async throws {
  let padding = String(repeating: "a", count: URLSessionClientTransport.responseBodyLimit)
  let stub = StubCoordinator([
    "/jobs/\(jobID)/attempts/1/result": .init(
      status: 409, body: try json(["reason": "stale_attempt", "detail": padding]))
  ])
  #expect(
    await (try makeTransport(stub)).send(.result(Data(), AttemptReference(jobID: jobID, attempt: 1)))
      == .unreachable)
}

/// The session keeps nothing between requests and goes through no proxy.
@Test(.timeLimit(.minutes(1))) func theSessionKeepsNothingAndUsesNoProxy() {
  let configuration = URLSessionClientTransport.hardened(.default, claimWaitMaximumSeconds: 25)
  #expect(configuration.connectionProxyDictionary?.isEmpty == true)
  #expect(configuration.httpCookieStorage == nil)
  #expect(configuration.urlCache == nil)
  #expect(configuration.urlCredentialStorage == nil)
  #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
}

/// A request waits 35 s beyond the longest claim wait configured, so a long poll is never cut short.
@Test(
  .timeLimit(.minutes(1)),
  arguments: WorkerLimits.claimWaitMaximumRange.lowerBound...WorkerLimits.claimWaitMaximumRange.upperBound)
func theRequestTimeoutOutlastsTheLongestClaimWait(maximum: Int64) {
  let configuration = URLSessionClientTransport.hardened(.default, claimWaitMaximumSeconds: maximum)
  #expect(configuration.timeoutIntervalForRequest == TimeInterval(maximum + 35))
  #expect(configuration.timeoutIntervalForResource > configuration.timeoutIntervalForRequest)
}

/// A prekey is PUT as its signed bytes; the answer names the prekey the coordinator holds, and a heartbeat reply's
/// `prekey_id` is read too.
@Test(.timeLimit(.minutes(1))) func aPrekeyIsPublishedAndTheHeldOneRead() async throws {
  let held = "6f1d3c1e-9a4b-4c55-8e2a-3b7d9f0a1c24"
  let stub = StubCoordinator([
    "/prekeys": .init(
      status: 200, body: try json(["node_id": "mac-1", "prekey_id": held, "expires_at": 1_800_172_800])),
    "/nodes/heartbeat": .init(
      status: 200,
      body: try json([
        "attempts": [Any](), "maximum_claim_wait_seconds": 20, "rosters": [Any](), "roster_version": 1,
        "prekey_id": held,
      ])),
  ])
  let transport = try makeTransport(stub)
  let id = try #require(UUID(uuidString: held))
  #expect(await transport.send(.publishPrekey(Data("prekey".utf8))) == .prekeyHeld(id))
  guard case .heartbeat(let reply) = await transport.send(.heartbeat(Data("heartbeat".utf8))) else {
    Issue.record("the heartbeat reply was not read")
    return
  }
  #expect(reply.prekeyID == id)
  #expect(stub.requests.map(\.method) == ["PUT", "POST"])
  #expect(stub.requests.first?.body == Data("prekey".utf8))
  #expect(stub.requests.first?.contentType == signedObjectMediaType)
}

/// A prekey id that is not one is an answer the API does not define.
@Test(.timeLimit(.minutes(1))) func aMalformedPrekeyIDIsUnreachable() async throws {
  let stub = StubCoordinator([
    "/prekeys": .init(status: 200, body: try json(["node_id": "mac-1", "prekey_id": "x", "expires_at": 1]))
  ])
  #expect(await (try makeTransport(stub)).send(.publishPrekey(Data())) == .unreachable)
}

/// A report is PUT as its signed bytes; 204 is taken, and a refusal read as its `Problem`.
@Test(.timeLimit(.minutes(1))) func aMetricsReportIsPutAndItsAnswerRead() async throws {
  let taken = StubCoordinator(["/nodes/metrics": .init(status: 204)])
  #expect(await (try makeTransport(taken)).send(.reportMetrics(Data("report".utf8))) == .accepted)
  #expect(taken.requests.map(\.method) == ["PUT"])
  #expect(taken.requests.first?.body == Data("report".utf8))
  #expect(taken.requests.first?.contentType == signedObjectMediaType)
  let stale = StubCoordinator([
    "/nodes/metrics": .init(status: 409, body: try json(["reason": "stale_report"]))
  ])
  #expect(
    await (try makeTransport(stale)).send(.reportMetrics(Data()))
      == .refused(CoordinatorProblem(status: 409, reason: "stale_report")))
}

/// Only a failure to connect says nothing was sent. Each other code can follow bytes that left, or is not documented as
/// unable to.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (URLError.Code.cannotConnectToHost, true), (.cannotFindHost, true), (.dnsLookupFailed, true),
    (.timedOut, false), (.networkConnectionLost, false), (.notConnectedToInternet, false),
    (.cancelled, false),
    (.secureConnectionFailed, false), (.badServerResponse, false), (.cannotParseResponse, false),
    (.resourceUnavailable, false), (.dataLengthExceedsMaximum, false), (.badURL, false),
  ])
func onlyAFailureToConnectIsNotSent(code: URLError.Code, notSent: Bool) {
  #expect((RequestNotSent(URLError(code)) != nil) == notSent, "\(code)")
}

@Test(.timeLimit(.minutes(1))) func anErrorThatIsNoURLErrorIsNotNotSent() {
  #expect(RequestNotSent(CancellationError()) == nil)
}

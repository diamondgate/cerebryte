import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteSession
import Foundation
import HTTPTypes
import Logging
import OpenAPIRuntime
import Synchronization
import Testing

@testable import CerebryteClient
@testable import CerebryteSessionClient

// The carrier over the generated client (docs/spec/session.md, "Over the API"): every answer the coordinator gives a
// session call, mapped as the session client expects it, and every refusal's reason checked before it is used.

/// Answers every request with one canned HTTP response, and keeps what was sent.
private final class CannedTransport: ClientTransport, Sendable {
  struct Canned: Sendable {
    var status: HTTPResponse.Status
    var contentType: String?
    var body: Data?
    var headers: HTTPFields = [:]
  }

  private let canned: Canned
  private let sent = Mutex<[(method: HTTPRequest.Method, path: String, body: Data?)]>([])

  init(_ canned: Canned) { self.canned = canned }

  var requests: [(method: HTTPRequest.Method, path: String, body: Data?)] { sent.withLock { $0 } }

  func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    let bytes: Data? = if let body { try await Data(collecting: body, upTo: 1 << 20) } else { nil }
    sent.withLock { $0.append((request.method, request.path ?? "", bytes)) }
    var fields = canned.headers
    if let contentType = canned.contentType { fields[.contentType] = contentType }
    return (HTTPResponse(status: canned.status, headerFields: fields), canned.body.map { HTTPBody($0) })
  }
}

private func carrier(_ canned: CannedTransport.Canned) throws -> (APICarrier<Client>, CannedTransport) {
  let transport = CannedTransport(canned)
  let api = Client(serverURL: try #require(URL(string: "http://127.0.0.1:23732")), transport: transport)
  return (APICarrier(api: api, logger: Logger(label: "test")), transport)
}

private func problem(_ status: HTTPResponse.Status, _ reason: String, retryAfter: Int? = nil)
  -> CannedTransport.Canned
{
  var headers: HTTPFields = [:]
  if let retryAfter, let name = HTTPField.Name("Retry-After") { headers[name] = "\(retryAfter)" }
  let body = try? JSONSerialization.data(withJSONObject: ["reason": reason])
  return CannedTransport.Canned(
    status: status, contentType: "application/json", body: body, headers: headers)
}

private let frameType = "application/vnd.cerebryte.session-frame"
private let signedType = "application/vnd.cerebryte.signed-object"

@Test(.timeLimit(.minutes(1)))
func responderHintIsTheCoordinatorsID() async throws {
  let (carrier, transport) = try carrier(
    .init(
      status: .ok, contentType: "application/json",
      body: Data(#"{"responder":"coordinator-1","suite":1}"#.utf8)))
  guard case .answer(let hint) = try await carrier.responder() else {
    Issue.record("not answered")
    return
  }
  #expect(hint == ResponderHint(id: "coordinator-1"))
  #expect(transport.requests.map(\.path) == ["/sessions/responder"])
}

@Test(.timeLimit(.minutes(1)))
func unavailableSessionsAreRefusedWithTheirRetryAfter() async throws {
  for reason in ["session_unavailable", "session_capacity"] {
    let (carrier, _) = try carrier(problem(.serviceUnavailable, reason, retryAfter: 7))
    guard case .refused(let refusal) = try await carrier.responder() else {
      Issue.record("\(reason) not refused")
      continue
    }
    #expect(refusal == CoordinatorProblem(status: 503, reason: reason, retryAfterSeconds: 7))
    #expect(refusal.isRetryable)
  }
}

@Test(.timeLimit(.minutes(1)))
func helloIsAnsweredWithTheAcceptBytes() async throws {
  let accept = Data((0..<300).map { UInt8($0 % 251) })
  let (carrier, transport) = try carrier(.init(status: .ok, contentType: signedType, body: accept))
  guard case .answer(let answered) = try await carrier.open(Data("hello".utf8)) else {
    Issue.record("not answered")
    return
  }
  #expect(answered == accept)
  #expect(transport.requests.map(\.path) == ["/sessions"])
  #expect(transport.requests.first?.body == Data("hello".utf8))
}

@Test(.timeLimit(.minutes(1)))
func anAcceptLargerThanAnyAcceptThrows() async throws {
  let (carrier, _) = try carrier(
    .init(status: .ok, contentType: signedType, body: Data(count: APICarrier<Client>.acceptLimit + 1)))
  await #expect(throws: (any Error).self) { _ = try await carrier.open(Data("hello".utf8)) }
}

@Test(.timeLimit(.minutes(1)))
func helloRefusalsCarryTheirReason() async throws {
  let (carrier, _) = try carrier(problem(.unauthorized, "peer_not_active"))
  guard case .refused(let refusal) = try await carrier.open(Data("hello".utf8)) else {
    Issue.record("not refused")
    return
  }
  #expect(refusal == CoordinatorProblem(status: 401, reason: "peer_not_active"))
}

@Test(.timeLimit(.minutes(1)))
func aFrameIsAnsweredWithTheResponseFrame() async throws {
  let response = Data(repeating: 0xA5, count: 120)
  let (carrier, transport) = try carrier(.init(status: .ok, contentType: frameType, body: response))
  guard case .answer(let answered) = try await carrier.exchange(Data("frame".utf8)) else {
    Issue.record("not answered")
    return
  }
  #expect(answered == response)
  #expect(transport.requests.map(\.path) == ["/sessions/frames"])
}

@Test(.timeLimit(.minutes(1)))
func finishAndCloseAreAnsweredWithNoFrame() async throws {
  let (carrier, _) = try carrier(.init(status: .noContent))
  guard case .answer(let answered) = try await carrier.exchange(Data("finish".utf8)) else {
    Issue.record("not answered")
    return
  }
  #expect(answered == nil)
}

@Test(.timeLimit(.minutes(1)))
func aFrameLargerThanAnyFrameThrows() async throws {
  let (carrier, _) = try carrier(
    .init(status: .ok, contentType: frameType, body: Data(count: Frame.maximumCount + 1)))
  await #expect(throws: (any Error).self) { _ = try await carrier.exchange(Data("frame".utf8)) }
}

@Test(.timeLimit(.minutes(1)))
func frameRefusalsCarryTheirReason() async throws {
  let refusals: [(HTTPResponse.Status, String)] = [
    (.unauthorized, "session_unknown"), (.badRequest, FrameRejection.counterOutOfOrder.rawValue),
    (.badRequest, "session_not_allowed"), (.serviceUnavailable, "session_unavailable"),
  ]
  for (status, reason) in refusals {
    let (carrier, _) = try carrier(problem(status, reason))
    guard case .refused(let refusal) = try await carrier.exchange(Data("frame".utf8)) else {
      Issue.record("\(reason) not refused")
      continue
    }
    #expect(refusal.status == status.code)
    #expect(refusal.reason == reason)
  }
}

@Test(.timeLimit(.minutes(1)))
func anAnswerTheOperationDoesNotDefineThrows() async throws {
  // A 200 with JSON where a frame belongs, and a problem under a status below 400.
  let (wrongType, _) = try carrier(.init(status: .ok, contentType: "application/json", body: Data("{}".utf8)))
  await #expect(throws: (any Error).self) { _ = try await wrongType.exchange(Data("frame".utf8)) }
  let (lowStatus, _) = try carrier(problem(.accepted, "session_unknown"))
  await #expect(throws: (any Error).self) { _ = try await lowStatus.exchange(Data("frame".utf8)) }
  let (noReason, _) = try carrier(
    .init(status: .unauthorized, contentType: "application/json", body: Data(#"{"detail":"x"}"#.utf8)))
  await #expect(throws: (any Error).self) { _ = try await noReason.open(Data("hello".utf8)) }
}

@Test(.timeLimit(.minutes(1)))
func aCoordinatorsReasonIsUsedOnlyWhenItIsAStableReason() async throws {
  let refused = [
    "", "Session_Unknown", "session unknown", "session_unknown\nlevel=critical", "\u{1B}[2Jcleared",
    "1st_reason", "_leading", "session-unknown",
    String(repeating: "a", count: ProblemReason.maximumLength + 1),
    "sessión_unknown", "session_unknown\u{202E}",
  ]
  for reason in refused {
    let (carrier, _) = try carrier(problem(.unauthorized, reason))
    guard case .refused(let refusal) = try await carrier.exchange(Data("frame".utf8)) else {
      Issue.record("not refused")
      continue
    }
    #expect(refusal.reason == ProblemReason.unrecognized, "\(reason.debugDescription)")
  }
  let longest = String(repeating: "a", count: ProblemReason.maximumLength)
  for reason in ["a", "session_unknown", "frame_rejected_2", longest] {
    #expect(ProblemReason.checked(reason) == reason)
  }
}

@Test(.timeLimit(.minutes(1)))
func aDirectoryAnswerDeliversItsRosters() async throws {
  let body = Data(
    #"{"rosters":["AQID"],"roster_version":4,"roster_checkpoint":"BAU=","prekeys":["Bg=="]}"#.utf8)
  let (carrier, transport) = try carrier(.init(status: .ok, contentType: "application/json", body: body))
  guard case .answer(let delivered) = try await carrier.directory(Data("request".utf8)) else {
    Issue.record("not answered")
    return
  }
  #expect(
    delivered == DeliveredRosters(rosters: [Data([1, 2, 3])], rosterVersion: 4, checkpoint: Data([4, 5])))
  #expect(transport.requests.map(\.path) == ["/directory"])
}

@Test(.timeLimit(.minutes(1)))
func anEnrollmentCallThatFailsIsUnreachableAndLogsNothingTheCoordinatorSent() async throws {
  let log = CapturedLog()
  let transport = CannedTransport(
    .init(status: .ok, contentType: "application/json", body: Data(#"{"secret\nline":1}"#.utf8)))
  let carrier = APICarrier(
    api: Client(serverURL: try #require(URL(string: "http://127.0.0.1:23732")), transport: transport),
    logger: log.logger)
  #expect(await carrier.send(.authority) == .unreachable)
  #expect(await carrier.send(.authority) == .unreachable)
  let failures = log.entries("coordinator_request_failed")
  #expect(failures.map(\.level) == [.warning, .debug])
  #expect(failures.allSatisfy { !"\($0.metadata)".contains("secret") })
}

@Test(.timeLimit(.minutes(1)))
func theCarrierReachesACoordinatorNamedByAnAddressLiteral() throws {
  #expect(throws: (any Error).self) { _ = try CoordinatorAddress("http://localhost:23732") }
  #expect(throws: (any Error).self) { _ = try CoordinatorAddress("https://192.0.2.1:23732") }
  _ = APICarrier(address: try CoordinatorAddress("http://192.0.2.1:23732"), logger: Logger(label: "test"))
  _ = APICarrier(address: try CoordinatorAddress("http://127.0.0.1:1"), logger: Logger(label: "test"))
}

private struct FailingTransport: ClientTransport {
  let failure: any Error

  func send(
    _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
  ) async throws -> (HTTPResponse, HTTPBody?) {
    throw failure
  }
}

/// The generated client wraps what its transport throws; the carrier's callers still tell a connection never made from
/// any other failure.
@Test(.timeLimit(.minutes(1))) func aTransportThatNeverConnectedIsNotSentWhateverTheClientWrapsItIn()
  async throws
{
  let api = Client(
    serverURL: try #require(URL(string: "http://127.0.0.1:23732")),
    transport: FailingTransport(failure: RequestNotSent()))
  let carrier = APICarrier(api: api, logger: Logger(label: "test"))
  let failure = try await #require(throws: (any Error).self) {
    try await carrier.exchange(Data("frame".utf8))
  }
  #expect(RequestNotSent.caused(failure))
}

@Test(.timeLimit(.minutes(1))) func anyOtherTransportFailureIsNotCalledNotSent() async throws {
  let api = Client(
    serverURL: try #require(URL(string: "http://127.0.0.1:23732")),
    transport: FailingTransport(failure: URLError(.networkConnectionLost)))
  let carrier = APICarrier(api: api, logger: Logger(label: "test"))
  let failure = try await #require(throws: (any Error).self) {
    try await carrier.exchange(Data("frame".utf8))
  }
  #expect(!RequestNotSent.caused(failure))
}

/// Over the real URL loading system: a refused connection is a request never sent.
@Test(.timeLimit(.minutes(1))) func aRefusedConnectionOverURLSessionIsNotSent() async throws {
  let carrier = APICarrier(
    address: try CoordinatorAddress("http://127.0.0.1:1"), logger: Logger(label: "test"))
  let failure = try await #require(throws: (any Error).self) {
    try await carrier.exchange(Data("frame".utf8))
  }
  #expect(RequestNotSent.caused(failure))
}

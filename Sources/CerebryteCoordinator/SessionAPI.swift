import CerebryteAPI
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation
import OpenAPIRuntime

extension CoordinatorAPI {
  public func getSessionResponder(
    _ input: Operations.getSessionResponder.Input
  ) async throws -> Operations.getSessionResponder.Output {
    await respond(.getSessionResponder, or: Operations.getSessionResponder.Output.default) {
      () async throws(APIProblem) -> Operations.getSessionResponder.Output in
      guard let sessions else { throw .sessionUnavailable }
      let identity = try await sessions.answeringIdentity()
      // The suite every handshake message is signed with (docs/spec/session.md).
      let suite = SignatureSuite.compositeMLDSA65ECDSAP256.rawValue
      return .ok(.init(body: .json(.init(responder: identity.id, suite: Int64(suite)))))
    }
  }

  public func openSession(_ input: Operations.openSession.Input) async throws -> Operations.openSession.Output
  {
    await respond(.openSession, or: Operations.openSession.Output.default) {
      () async throws(APIProblem) -> Operations.openSession.Output in
      guard let sessions else { throw .sessionUnavailable }
      let hello = try await collect(input.body, upTo: Self.requestBodyLimit)
      let accept = try await sessions.open(hello, from: RequestOrigin.effective)
      return .ok(.init(body: .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(accept))))
    }
  }

  public func exchangeSessionFrame(
    _ input: Operations.exchangeSessionFrame.Input
  ) async throws -> Operations.exchangeSessionFrame.Output {
    await respond(.exchangeSessionFrame, or: Operations.exchangeSessionFrame.Output.default) {
      () async throws(APIProblem) -> Operations.exchangeSessionFrame.Output in
      guard let sessions else { throw .sessionUnavailable }
      guard case .application_vnd_period_cerebryte_period_session_hyphen_frame(let stream) = input.body else {
        throw .unsupportedMediaType
      }
      _ = try await sessions.answeringIdentity()
      // The listener the frame arrived on: only a session its hello opened there is found.
      let origin = RequestOrigin.effective
      let frame = try await collectFrame(stream) { header throws(APIProblem) in
        try sessions.screen(header, from: origin)
      }
      guard let answer = try await sessions.exchange(frame, from: origin) else { return .noContent(.init()) }
      return .ok(.init(body: .application_vnd_period_cerebryte_period_session_hyphen_frame(HTTPBody(answer))))
    }
  }
}

/// A frame's bytes, refused once they exceed the largest frame. `screen` sees the header as soon as it has arrived,
/// and before anything more is read; a short frame is screened at its end.
private func collectFrame(
  _ stream: HTTPBody, screen: (Data) throws(APIProblem) -> Void
) async throws(APIProblem) -> Data {
  var bytes = Data()
  var screened = false
  do {
    for try await chunk in stream {
      guard bytes.count + chunk.count <= Frame.maximumCount else { throw APIProblem.bodyTooLarge }
      bytes.append(contentsOf: chunk)
      if !screened, bytes.count >= Frame.headerCount {
        try screen(bytes)
        screened = true
      }
    }
  } catch let problem as APIProblem {
    throw problem
  } catch {
    throw .bodyUnreadable
  }
  if !screened { try screen(bytes) }
  return bytes
}

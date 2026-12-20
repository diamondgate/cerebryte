import CerebryteAPI
import CerebryteProtocol
import CerebryteSession
import OpenAPIRuntime

extension CoordinatorAPI {
  public func getSessionResponder(
    _ input: Operations.getSessionResponder.Input
  ) async throws -> Operations.getSessionResponder.Output {
    await respond(or: Operations.getSessionResponder.Output.default) {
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
    await respond(or: Operations.openSession.Output.default) {
      () async throws(APIProblem) -> Operations.openSession.Output in
      guard let sessions else { throw .sessionUnavailable }
      let hello = try await collect(input.body, upTo: Self.requestBodyLimit)
      let accept = try await sessions.open(hello)
      return .ok(.init(body: .application_vnd_period_cerebryte_period_signed_hyphen_object(HTTPBody(accept))))
    }
  }

  public func exchangeSessionFrame(
    _ input: Operations.exchangeSessionFrame.Input
  ) async throws -> Operations.exchangeSessionFrame.Output {
    await respond(or: Operations.exchangeSessionFrame.Output.default) {
      () async throws(APIProblem) -> Operations.exchangeSessionFrame.Output in
      guard let sessions else { throw .sessionUnavailable }
      guard case .application_vnd_period_cerebryte_period_session_hyphen_frame(let stream) = input.body else {
        throw .unsupportedMediaType
      }
      let frame = try await collect(stream, upTo: Frame.maximumCount)
      guard let answer = try await sessions.exchange(frame) else { return .noContent(.init()) }
      return .ok(.init(body: .application_vnd_period_cerebryte_period_session_hyphen_frame(HTTPBody(answer))))
    }
  }
}

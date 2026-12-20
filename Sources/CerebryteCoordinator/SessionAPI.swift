import CerebryteAPI

extension CoordinatorAPI {
  public func getSessionResponder(
    _ input: Operations.getSessionResponder.Input
  ) async throws -> Operations.getSessionResponder.Output {
    await respond(or: Operations.getSessionResponder.Output.default) {
      () async throws(APIProblem) -> Operations.getSessionResponder.Output in
      throw .sessionUnavailable
    }
  }

  public func openSession(_ input: Operations.openSession.Input) async throws -> Operations.openSession.Output
  {
    await respond(or: Operations.openSession.Output.default) {
      () async throws(APIProblem) -> Operations.openSession.Output in
      throw .sessionUnavailable
    }
  }

  public func exchangeSessionFrame(
    _ input: Operations.exchangeSessionFrame.Input
  ) async throws -> Operations.exchangeSessionFrame.Output {
    await respond(or: Operations.exchangeSessionFrame.Output.default) {
      () async throws(APIProblem) -> Operations.exchangeSessionFrame.Output in
      throw .sessionUnavailable
    }
  }
}

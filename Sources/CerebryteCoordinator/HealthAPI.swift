import CerebryteAPI
import CerebryteCore

/// Implements the generated API protocol for the coordinator.
public struct CoordinatorAPI: APIProtocol {
  public init() {}

  public func getHealth(_ input: Operations.getHealth.Input) async throws
    -> Operations.getHealth.Output
  {
    .ok(.init(body: .json(.init(status: .ok, version: CerebryteVersion.current))))
  }
}

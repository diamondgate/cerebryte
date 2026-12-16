import CerebryteCore

/// Describes this worker process when it reports to the fleet.
public struct WorkerIdentity: Sendable, Equatable {
  public let version: String

  public init(version: String = CerebryteVersion.current) {
    self.version = version
  }
}

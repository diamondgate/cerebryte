import CerebryteAPI
import CerebryteProtocol
import CerebryteQueue
import Foundation
import Logging

extension CoordinatorAPI {
  public func publishRelayAdmission(
    _ input: Operations.publishRelayAdmission.Input
  ) async throws -> Operations.publishRelayAdmission.Output {
    await respond(.publishRelayAdmission, or: Operations.publishRelayAdmission.Output.default) {
      () async throws(APIProblem) in
      let object = try await collect(input.body, upTo: Self.relayAdmissionBodyLimit)
      let publication = try await loggedOnceAMinute("relay_admission_publication_refused") {
        () async throws(APIProblem) in
        try await queued { try await queue.publishRelayAdmission(object, outsideASession: admission) }
      }
      if publication.kept { await logKept(publication.held) }
      return .ok(.init(body: .json(Components.Schemas.RelayAdmissionState(publication))))
    }
  }

  /// Logs a record kept, and warns when it does not list the coordinator's own identity to route: the relay then
  /// carries none of the coordinator's sessions (docs/spec/relay.md, "Admission"). Never a refusal, since the vault
  /// signs the roster's projection, whatever it says.
  private func logKept(_ held: HeldRelayAdmission) async {
    let record = held.record
    logger.info(
      "relay_admission_kept",
      metadata: [
        "version": "\(record.rosterVersion)", "issued_at": "\(record.issuedAt)",
        "expires_at": "\(held.expiresAt)", "identities": "\(record.identities.count)",
        "content_hash": "\(record.contentHash.lowercaseHex)",
        "development": "\(record.acceptedUnderDevelopmentKey)",
      ])
    guard let own = try? await queue.coordinatorIdentity(),
      !record.identities.contains(where: { $0.id == own.nodeID && $0.uses.contains(.route) })
    else { return }
    logger.warning(
      "relay_admission_omits_coordinator",
      metadata: ["version": "\(record.rosterVersion)", "node_id": "\(own.nodeID)"])
  }
}

extension Components.Schemas.RelayAdmissionState {
  init(_ publication: RelayAdmissionPublication) {
    let record = publication.held.record
    self.init(
      relay_id: publication.relayID, roster_version: Int64(clamping: record.rosterVersion),
      issued_at: record.issuedAt, expires_at: publication.held.expiresAt,
      content_hash: record.contentHash.lowercaseHex, identities: Int64(record.identities.count),
      development: record.acceptedUnderDevelopmentKey)
  }
}

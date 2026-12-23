import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import Synchronization

/// What a directory request is answered with (docs/spec/job-queue.md, "The directory"): the rosters newer than the
/// one the requester signed under, as a heartbeat reply carries them, and the newest valid prekey of every active
/// node, exact signed bytes. The coordinator adds no authority: the requester checks every roster and prekey itself.
public struct Directory: Equatable, Sendable {
  public let roster: RosterDelivery
  /// In ascending byte order of node id.
  public let prekeys: [HeldPrekey]
}

extension JobQueue {
  /// The identity kinds that may read the directory: every kind, since any enrolled identity may seal.
  static let directoryReaders: Set<IdentityKind> = [.node, .console, .operatorDevice, .clientDevice, .agent]

  /// The longest a `directory-request` may live: like every request answered at once.
  public static let directoryRequestLifetime: Int64 = 120

  /// Answers a signed `directory-request` by an active identity holding `roster.read`. The request is recorded
  /// against replay, so a captured one cannot be answered again. Outside a session, `admission` bounds the check of
  /// its signatures and charges it to its signer as it is recorded; inside one, the session's request was
  /// charged, so it is nil.
  public nonisolated func readDirectory(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> Directory {
    do throws(QueueRejection) {
      let check = { [gate] () throws(QueueRejection) -> CheckedRequest<DirectoryRequestBody> in
        try gate.check(
          encoded, as: .directoryRequest, from: Self.directoryReaders, body: DirectoryRequestBody.self,
          maximumLifetimes: [.directoryRequest: Self.directoryRequestLifetime])
      }
      let request: CheckedRequest<DirectoryRequestBody>
      if let admission {
        request = try admission.verifying(.readDirectory, check)
      } else {
        request = try check()
      }
      let directory = try await readDirectory(request, admission: admission)
      metrics.increment(MetricCatalog.directoryRequestsTotal, labels: [LabelValue(HandlingResult.accepted)])
      return directory
    } catch {
      metrics.increment(MetricCatalog.directoryRequestsTotal, labels: [LabelValue(HandlingResult.refused)])
      throw error
    }
  }

  func readDirectory(
    _ request: CheckedRequest<DirectoryRequestBody>, admission: (any OutsideSessionAdmission)?
  ) throws(QueueRejection) -> Directory {
    try requireCheckedUnderCurrentRoster(request)
    guard !request.isRepeat else { throw .object(.replayed) }
    try authorize(.rosterRead, request, attributes: RequestAttributes())
    let roster = request.trust.roster
    let now = self.now
    let prekeys = try accept(request) { connection, _ in
      // Charged only once this read holds its replay record, so copies sent beside it charge nothing; a refusal
      // rolls the record back, so the same bytes may be sent again.
      try admission?.charge(.identity(request.signer.id))
      return try connection.prekeys().filter { Self.dropReason(for: $0, under: roster, at: now) == nil }
    }
    guard let prekeys else { throw .object(.replayed) }
    return Directory(
      roster: try delivery(after: request.object.header.rosterVersion),
      prekeys: prekeys.sorted { Data($0.node.utf8).lexicographicallyPrecedes(Data($1.node.utf8)) })
  }
}

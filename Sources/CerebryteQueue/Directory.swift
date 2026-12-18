import CerebryteJobs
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
  /// against replay, so a captured one cannot be answered again.
  public nonisolated func readDirectory(_ encoded: Data) async throws(QueueRejection) -> Directory {
    do throws(QueueRejection) {
      let request = try gate.check(
        encoded, as: .directoryRequest, from: Self.directoryReaders, body: DirectoryRequestBody.self,
        maximumLifetimes: [.directoryRequest: Self.directoryRequestLifetime])
      let directory = try await readDirectory(request)
      directoryRequestCounts.withLock { $0["answered", default: 0] += 1 }
      return directory
    } catch {
      directoryRequestCounts.withLock { $0[error.reason, default: 0] += 1 }
      throw error
    }
  }

  /// Directory requests since the queue started, by result: `answered`, or the reason refused.
  public nonisolated var directoryRequests: [String: Int] { directoryRequestCounts.withLock { $0 } }

  func readDirectory(_ request: CheckedRequest<DirectoryRequestBody>) throws(QueueRejection) -> Directory {
    try requireCheckedUnderCurrentRoster(request)
    guard !request.isRepeat else { throw .object(.replayed) }
    try authorize(.rosterRead, request, attributes: RequestAttributes())
    let roster = request.trust.roster
    let now = self.now
    let prekeys = try accept(request) { connection, _ in
      try connection.prekeys().filter { Self.dropReason(for: $0, under: roster, at: now) == nil }
    }
    guard let prekeys else { throw .object(.replayed) }
    return Directory(
      roster: try delivery(after: request.object.header.rosterVersion),
      prekeys: prekeys.sorted { Data($0.node.utf8).lexicographicallyPrecedes(Data($1.node.utf8)) })
  }
}

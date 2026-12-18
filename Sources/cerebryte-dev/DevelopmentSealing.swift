import CerebryteJobs
import CerebryteProtocol
import Foundation

/// **Insecure, development only.** Sealing a development submitter's jobs: reading the prekey directory, checking
/// what it carries against the fleet's own signed rosters, and sealing each job's payload to its recipients.
extension DevelopmentFleet {
  static let directoryRequestLifetime: Int64 = 60

  /// Signs a `directory-request` as the development submitter, under the newest signed roster in `fleetDirectory`.
  static func signDirectoryRequest(fleetDirectory: String, at now: Int64) throws -> Data {
    try signAsSubmitter(
      .directoryRequest, body: try JSONEncoder().encode(DirectoryRequestBody()),
      lifetime: directoryRequestLifetime,
      fleetDirectory: fleetDirectory, at: now)
  }

  /// A sealed job spec, its job id, and how its recipients were chosen.
  struct SealedJob {
    let signed: Data
    let jobID: String
    /// The nodes it is sealed to, in ascending byte order.
    let recipients: [String]
    /// Nodes whose grant covers the job but that are not recipients, and why.
    let leftOut: [RecipientSelection.LeftOut]
    /// Prekeys of the directory reply that failed their checks, and why.
    let refused: [DirectoryPrekeys.Refused]
  }

  /// Signs `job` as the development submitter, its payload sealed to the recipients that `reply`, a directory
  /// answer, offers prekeys for. The prekeys are checked against the fleet's signed rosters, verified as a chain
  /// from version 1 under the development key, never on the coordinator's word. A job no node could open is not
  /// signed.
  static func signJob(
    fleetDirectory: String, job: DiagnosticJob, directory reply: Data, at now: Int64
  ) throws -> SealedJob {
    let payload = try JSONEncoder().encode(
      JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: job.runSeconds, exitCode: job.exitCode))))
    let schedule = Schedule(
      jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: job.memoryBytes),
      retrySafety: job.retrySafety, maxRuntimeSeconds: job.maxRuntimeSeconds)
    let valid: ValidSchedule
    do {
      valid = try JobSpecBody(schedule: schedule, payload: payload).validated()
    } catch {
      throw DevelopmentFleetError.invalidJob(error.detail ?? error.reason)
    }
    do {
      _ = try ValidPayload(decoding: payload)
    } catch {
      throw DevelopmentFleetError.invalidJob(error.detail)
    }
    _ = try listedSubmitter(in: fleetDirectory)
    let clock = FixedWallClock(now)
    let roster = try verifiedRoster(in: fleetDirectory, clock: clock)
    let prekeys = DirectoryPrekeys(
      try directoryPrekeys(in: reply), under: roster, highestEpochSeen: roster.document.epoch, clock: clock)
    let selection = RecipientSelection(for: valid, in: roster, prekeys: prekeys.prekeys, at: now)
    let uniqueID = SignedObjectHeader.newUniqueID()
    let sealed: Data
    do {
      sealed = try SealedBox.seal(
        payload, to: selection.recipients,
        binding: JobPayloadSeal.binding(
          fleetID: roster.document.fleetID, signer: .rosterKey(submitterID), uniqueID: uniqueID))
    } catch {
      throw DevelopmentFleetError.notSealed(error)
    }
    let signed = try signAsSubmitter(
      .jobSpec, body: try JSONEncoder().encode(JobSpecBody(schedule: schedule, payload: sealed)),
      lifetime: jobLifetime, fleetDirectory: fleetDirectory, at: now, uniqueID: uniqueID)
    return SealedJob(
      signed: signed, jobID: try SignedObject(parsing: signed).contentHash.lowercaseHex,
      recipients: selection.prekeys.map(\.node), leftOut: selection.leftOut, refused: prekeys.refused)
  }

  /// The prekeys a directory answer carries, exact signed bytes.
  private static func directoryPrekeys(in reply: Data) throws -> [Data] {
    struct Reply: Decodable {
      let prekeys: [Data]
    }
    do {
      return try JSONDecoder().decode(Reply.self, from: reply).prekeys
    } catch {
      throw DevelopmentFleetError.malformedDirectoryReply
    }
  }

  /// The newest signed roster in `fleetDirectory`, verified with every roster before it from version 1, as a node
  /// of the fleet verifies the chain.
  private static func verifiedRoster(in fleetDirectory: String, clock: any WallClock) throws -> VerifiedRoster
  {
    let latest = try latestRoster(in: fleetDirectory).document
    let trust = FleetTrust(
      fleetID: latest.fleetID,
      rosters: .insecureDevelopment(developmentKey: try loadKey(fleetDirectory: fleetDirectory).publicKey))
    let verifier = trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore())
    var current: VerifiedRoster?
    for version in 1...latest.version {
      let path = "\(fleetDirectory)/roster-\(version).cbo"
      let next = try verifier.verify(
        try Data(contentsOf: URL(fileURLWithPath: path)), current: current,
        highestEpochSeen: current?.document.epoch ?? 0)
      current = next
    }
    guard let current else { throw DevelopmentFleetError.noRoster(fleetDirectory) }
    return current
  }
}

/// A wall clock stopped at `now`, so the rosters and prekeys are judged at the time the job is signed.
private struct FixedWallClock: WallClock {
  let seconds: Int64

  init(_ seconds: Int64) { self.seconds = seconds }

  func now() -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
}

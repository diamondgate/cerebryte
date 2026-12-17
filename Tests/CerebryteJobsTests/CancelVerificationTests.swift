import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

// A worker's checks on a cancel relayed with a `stop` (docs/spec/worker.md, "Verifying a cancel"). A cancel that
// fails is not obeyed, and the attempt keeps running.

/// A job the laptop submitted, admitted by a worker on the mac, and what that worker records for cancels of it.
private struct Scene {
  let fleet: Fleet
  let worker: WorkerVerifier
  let target: CancelTarget

  init(roster change: (inout RosterDocument) -> Void = { _ in }, by submitter: String = Fleet.laptop) throws {
    fleet = try Fleet()
    worker = fleet.worker(try fleet.tieredRoster(change))
    let job = try worker.admit(try fleet.spec(by: submitter))
    target = CancelTarget(jobID: job.jobID, submitter: job.submitter, jobClass: job.schedule.jobClass)
  }

  func cancel(
    by signer: String = Fleet.laptop, jobID: String? = nil, lifetime: Int64 = 300, audience: String? = nil,
    touched: Bool = false
  ) throws -> Data {
    try fleet.sign(
      .jobCancel, body: fleet.encode(CancelBody(jobID: jobID ?? target.jobID)), by: signer,
      lifetime: lifetime,
      audience: audience, presenceKey: touched ? fleet.laptopPresenceKey : nil)
  }
}

private func expectCancelRefusal<T>(
  _ expected: CancelRefusal, sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> T
) {
  do {
    _ = try body()
    Issue.record("expected \(expected.reason), but the cancel was obeyed", sourceLocation: sourceLocation)
  } catch {
    #expect(error as? CancelRefusal == expected, sourceLocation: sourceLocation)
  }
}

@Test(.timeLimit(.minutes(1))) func theSubmittersOwnCancelIsObeyed() throws {
  let scene = try Scene()
  for touched in [false, true] {
    let cancel = try scene.cancel(touched: touched)
    let accepted = try scene.worker.checkCancel(cancel, for: scene.target)
    #expect(!accepted.isRedelivery)
    #expect(accepted.contentHash == (try SignedObject(parsing: cancel).contentHash))
    try scene.worker.commit(accepted)
  }
}

/// diamondgate/cerebryte#12: a cancel from another identity is refused, whatever its own grants allow.
@Test(.timeLimit(.minutes(1)), arguments: [Fleet.phone, Fleet.agent])
func aCancelFromAnotherIdentityIsNotObeyed(canceller: String) throws {
  let scene = try Scene()
  expectCancelRefusal(.notOwn) {
    try scene.worker.checkCancel(try scene.cancel(by: canceller), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func aCancelForAnotherJobIsNotObeyed() throws {
  let scene = try Scene()
  let other = String(repeating: "ab", count: 32)
  expectCancelRefusal(.jobMismatch) {
    try scene.worker.checkCancel(try scene.cancel(jobID: other), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func theCancelMustPassEveryCheckAgainstTheWorkersRoster() throws {
  let scene = try Scene()
  let worker = scene.worker
  expectCancelRefusal(.object(.wrongAudience)) {
    try worker.checkCancel(try scene.cancel(audience: "coordinator"), for: scene.target)
  }
  expectCancelRefusal(.object(.lifetimeTooLong)) {
    try worker.checkCancel(try scene.cancel(lifetime: 301), for: scene.target)
  }
  expectCancelRefusal(.object(.malformed)) { try worker.checkCancel(Data([0x00]), for: scene.target) }
  expectCancelRefusal(.object(.unexpectedObjectType)) {
    try worker.checkCancel(try scene.fleet.spec(), for: scene.target)
  }
  expectCancelRefusal(.body(.unknownField)) {
    try worker.checkCancel(
      try scene.fleet.sign(
        .jobCancel, body: Data(#"{"job_id": "\#(scene.target.jobID)", "attempt": 1}"#.utf8), by: Fleet.laptop,
        lifetime: 300),
      for: scene.target)
  }
}

/// The worker stays strict about expiry: a cancel held past its lifetime is not obeyed (the coordinator keeps the
/// newest cancel, so the submitter's next one reaches the worker).
@Test(.timeLimit(.minutes(1))) func anExpiredCancelIsNotObeyed() throws {
  let scene = try Scene()
  let cancel = try scene.cancel()
  scene.fleet.clock.advance(by: TimeInterval(300 + SignedObjectVerifier.clockTolerance + 1))
  expectCancelRefusal(.object(.expired)) { try scene.worker.checkCancel(cancel, for: scene.target) }
}

@Test(.timeLimit(.minutes(1)), arguments: [Fleet.mac, Fleet.console])
func aNodeOrConsoleCancelIsNotObeyed(signer: String) throws {
  let scene = try Scene()
  expectCancelRefusal(.wrongIdentityKind) {
    try scene.worker.checkCancel(try scene.cancel(by: signer), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func aSubmitterWithoutJobsCancelIsNotObeyed() throws {
  let scene = try Scene { document in
    for index in document.roles.indices where document.roles[index].name == "operator-submit" {
      document.roles[index].grants.removeAll { $0.permission == "jobs.cancel" }
    }
  }
  expectCancelRefusal(.permissionDenied(.permissionNotGranted)) {
    try scene.worker.checkCancel(try scene.cancel(), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func aTouchedCancelMeetsADeviceGrant() throws {
  let scene = try Scene { Fleet.condition("jobs.cancel", of: "operator-submit", to: .device, in: &$0) }
  #expect(try !scene.worker.checkCancel(try scene.cancel(touched: true), for: scene.target).isRedelivery)
  expectCancelRefusal(.permissionDenied(.presenceRequired)) {
    try scene.worker.checkCancel(try scene.cancel(), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func aCancelOfAClassOutsideTheGrantIsNotObeyed() throws {
  let scene = try Scene {
    Fleet.scope(
      "jobs.cancel", of: "operator-submit", to: GrantScope(jobClasses: ["build"], own: true), in: &$0)
  }
  expectCancelRefusal(.permissionDenied(.outOfScope)) {
    try scene.worker.checkCancel(try scene.cancel(), for: scene.target)
  }
}

@Test(.timeLimit(.minutes(1))) func aSuspendedSubmittersCancelIsNotObeyed() throws {
  let fleet = try Fleet()
  let admitted = try fleet.worker(try fleet.tieredRoster()).admit(try fleet.spec())
  let suspended = try fleet.tieredRoster { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].status = .suspended
    }
  }
  let target = CancelTarget(jobID: admitted.jobID, submitter: Fleet.laptop, jobClass: DiagnosticTask.jobClass)
  let cancel = try fleet.cancel(admitted.jobID)
  expectCancelRefusal(.object(.signerNotActive)) {
    try fleet.worker(suspended).checkCancel(cancel, for: target)
  }
}

/// The same cancel arrives with every heartbeat reply until the result lands; once obeyed, it is obeyed again
/// without another check, even after it expires, and so is a mirrored copy of it.
@Test(.timeLimit(.minutes(1))) func theCancelAlreadyObeyedIsObeyedAgain() throws {
  let scene = try Scene()
  let cancel = try scene.cancel()
  let accepted = try scene.worker.checkCancel(cancel, for: scene.target)
  try scene.worker.commit(accepted)
  var obeyed = scene.target
  obeyed.obeyedCancel = accepted.contentHash
  scene.fleet.clock.advance(by: TimeInterval(300 + SignedObjectVerifier.clockTolerance + 1))
  for copy in [cancel, try mirrored(cancel)] {
    let again = try scene.worker.checkCancel(copy, for: obeyed)
    #expect(again.isRedelivery)
    #expect(again.contentHash == accepted.contentHash)
    try scene.worker.commit(again)
  }
}

/// A recorded cancel relayed for an attempt that did not obey it is a replay: another attempt, or a mirrored copy
/// presented as new.
@Test(.timeLimit(.minutes(1))) func aRecordedCancelForAnotherAttemptIsAReplay() throws {
  let scene = try Scene()
  let cancel = try scene.cancel()
  try scene.worker.commit(try scene.worker.checkCancel(cancel, for: scene.target))
  expectCancelRefusal(.object(.replayed)) { try scene.worker.checkCancel(cancel, for: scene.target) }
  expectCancelRefusal(.object(.replayed)) {
    try scene.worker.checkCancel(try mirrored(cancel), for: scene.target)
  }
  var otherObeyed = scene.target
  otherObeyed.obeyedCancel = Data(repeating: 0x22, count: 32)
  expectCancelRefusal(.object(.replayed)) { try scene.worker.checkCancel(cancel, for: otherObeyed) }
}

@Test(.timeLimit(.minutes(1))) func aCancelUnderANewerRosterOrWithABrokenReplayStoreRefusesNothing() throws {
  let scene = try Scene()
  let newer = try scene.fleet.sign(
    .jobCancel, body: scene.fleet.encode(CancelBody(jobID: scene.target.jobID)), by: Fleet.laptop,
    lifetime: 300, rosterVersion: 3)
  do {
    _ = try scene.worker.checkCancel(newer, for: scene.target)
    Issue.record("a cancel under a newer roster was obeyed")
  } catch {
    #expect(error == .object(.rosterStale))
    #expect(error.isTransient)
  }
  let worker = scene.fleet.worker(try scene.fleet.tieredRoster(), replayStore: BrokenReplayStore())
  let cancel = try scene.cancel()
  do {
    _ = try worker.checkCancel(cancel, for: scene.target)
    Issue.record("a cancel was obeyed without a replay store")
  } catch {
    #expect(error == .object(.replayStoreUnavailable))
    #expect(error.isTransient)
  }
  #expect(!CancelRefusal.notOwn.isTransient)
  #expect(!CancelRefusal.object(.replayed).isTransient)
  #expect(CancelRefusal.notOwn.reason == "not_own")
  #expect(CancelRefusal.jobMismatch.reason == "job_mismatch")
}

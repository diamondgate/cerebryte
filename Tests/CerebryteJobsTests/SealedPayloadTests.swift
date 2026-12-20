import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

// Opening a job's payload, inside check 3 of the worker's checks (docs/spec/worker.md, "Verifying a job spec"):
// after the schedule, before the payload's own rules. Every failure is a refusal that excludes the node.

/// The box a spec carries.
private func box(of spec: Data) throws -> Data {
  let body = try StrictJSONBody.decode(JobSpecBody.self, from: try SignedObject(parsing: spec).body)
  return try #require(Data(base64Encoded: body.payload))
}

private let task = JobPayload(task: diagnosticTask)

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSealedPayloadIsOpenedByEachRecipientAndNoOneElse() throws {
  let fleet = try Fleet()
  let roster = try fleet.tieredRoster()
  let spec = try fleet.spec(sealedTo: [Fleet.mac, Fleet.otherMac])
  #expect(try fleet.worker(roster).admit(spec).payload.task == diagnosticTask)
  #expect(try fleet.worker(roster, node: Fleet.otherMac).admit(spec).payload.task == diagnosticTask)
  // A job sealed to other nodes, which a hostile coordinator offers this one anyway.
  expectRefusal(.sealedPayload(.box(.notARecipient))) {
    try fleet.worker(roster, node: Fleet.linux).admit(spec)
  }
}

/// A cleartext payload, even one that would pass every rule of a payload, is refused, under any trust.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [Fleet.Trust.development, .production])
func aCleartextPayloadIsRefused(trust: Fleet.Trust) throws {
  let fleet = try Fleet(trust: trust)
  let roster = try fleet.tieredRoster()
  expectRefusal(.sealedPayload(.notSealed)) {
    try fleet.worker(roster).admit(try fleet.spec(sealedPayload: try fleet.encode(task)))
  }
  expectRefusal(.sealedPayload(.notSealed)) {
    try fleet.worker(roster).admit(try fleet.spec(sealedPayload: Data()))
  }
}

/// A payload that begins as a box but does not parse exactly, or names a suite this build does not implement.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoxThatDoesNotParseIsRefused() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let sealed = try box(of: try fleet.spec())
  expectRefusal(.sealedPayload(.box(.invalidSealedPayload))) {
    try worker.admit(try fleet.spec(sealedPayload: sealed + Data([0])))
  }
  expectRefusal(.sealedPayload(.box(.invalidSealedPayload))) {
    try worker.admit(try fleet.spec(sealedPayload: Data([0x00, 0x01])))
  }
  var unknownSuite = sealed
  unknownSuite[unknownSuite.startIndex + 3] = 0x7F
  expectRefusal(.sealedPayload(.box(.unknownSuite))) {
    try worker.admit(try fleet.spec(sealedPayload: unknownSuite))
  }
}

/// The node no longer holds the prekey the box names for it, or holds another key under that id.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoxForAPrekeyNotHeldIsRefused() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  expectRefusal(.sealedPayload(.box(.prekeyNotHeld))) { try worker.admit(spec, privateKey: { _ in nil }) }
  let other = try Fleet.prekeyKey(for: Fleet.otherMac)
  expectRefusal(.sealedPayload(.box(.unsealFailed))) { try worker.admit(spec, privateKey: { _ in other }) }
}

/// A box is bound to the spec that carries it: lifted into another submitter's spec, or into another spec of the
/// same submitter, it does not open; nor does one whose content was changed.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBoxLiftedOrChangedDoesNotOpen() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let agents = try box(of: try fleet.spec(by: Fleet.agent))
  expectRefusal(.sealedPayload(.box(.unsealFailed))) {
    try worker.admit(try fleet.spec(sealedPayload: agents))
  }
  let laptops = try box(of: try fleet.spec())
  expectRefusal(.sealedPayload(.box(.unsealFailed))) {
    try worker.admit(try fleet.spec(sealedPayload: laptops))
  }
  let uniqueID = SignedObjectHeader.newUniqueID()
  let original = try fleet.sealed(
    try fleet.encode(task), to: Fleet.nodes, by: Fleet.laptop, uniqueID: uniqueID)
  #expect(
    try worker.admit(try fleet.spec(sealedPayload: original, uniqueID: uniqueID)).payload.task
      == diagnosticTask)
  // Replay records are per signer, so another submitter may reuse the unique id; the signer in the binding
  // still keeps the box from opening in its spec.
  expectRefusal(.sealedPayload(.box(.unsealFailed))) {
    try fleet.worker(try fleet.tieredRoster()).admit(
      try fleet.spec(by: Fleet.agent, sealedPayload: original, uniqueID: uniqueID))
  }
  var tampered = original
  tampered[tampered.endIndex - 1] ^= 1
  expectRefusal(.sealedPayload(.box(.unsealFailed))) {
    try worker.admit(try fleet.spec(sealedPayload: tampered, uniqueID: SignedObjectHeader.newUniqueID()))
  }
  expectRefusal(.sealedPayload(.box(.unsealFailed))) {
    try fleet.worker(try fleet.tieredRoster()).admit(
      try fleet.spec(sealedPayload: tampered, uniqueID: uniqueID))
  }
}

/// The opened payload still meets the payload's rules.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anOpenedPayloadThatBreaksItsRulesIsInvalid() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let uniqueID = SignedObjectHeader.newUniqueID()
  let sealed = try fleet.sealed(Data("{}".utf8), to: [Fleet.mac], by: Fleet.laptop, uniqueID: uniqueID)
  expectRefusal(.invalidPayload(InvalidPayload(detail: "malformed_body"))) {
    try worker.admit(try fleet.spec(sealedPayload: sealed, uniqueID: uniqueID))
  }
}

/// The schedule is checked before the payload is opened, so a spec breaking both is refused for its schedule.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theScheduleIsCheckedBeforeThePayloadIsOpened() throws {
  let fleet = try Fleet()
  var schedule = diagnosticSchedule
  schedule.maxRuntimeSeconds = 0
  expectRefusal(.invalidBody(.invalidBody("max_runtime_seconds must be positive"))) {
    try fleet.worker(try fleet.tieredRoster()).admit(
      try fleet.spec(schedule: schedule, sealedPayload: Data()))
  }
}

/// A later attempt of a sealed job opens the same box again.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aLaterAttemptOfASealedJobOpensItAgain() throws {
  let fleet = try Fleet()
  let worker = fleet.worker(try fleet.tieredRoster())
  let spec = try fleet.spec()
  try worker.commit(try worker.admit(spec))
  let again = try worker.admit(spec, attempt: 2, history: JobHistory(highestAttempt: 1, executed: true))
  #expect(again.isRepeat)
  #expect(again.payload.task == diagnosticTask)
  expectRefusal(.sealedPayload(.box(.prekeyNotHeld))) {
    try worker.admit(
      spec, attempt: 3, history: JobHistory(highestAttempt: 2, executed: true), privateKey: { _ in nil })
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everySealingRefusalHasItsReason() {
  let reasons = [
    WorkerRefusal.sealedPayload(.notSealed), .sealedPayload(.box(.invalidSealedPayload)),
    .sealedPayload(.box(.unknownSuite)), .sealedPayload(.box(.suiteBelowFloor)),
    .sealedPayload(.box(.notARecipient)), .sealedPayload(.box(.prekeyNotHeld)),
    .sealedPayload(.box(.unsealFailed)), .sealedPayload(.box(.invalidPadding)),
  ].map(\.reason)
  #expect(
    reasons == [
      "payload_not_sealed", "invalid_sealed_payload", "unknown_suite", "suite_below_floor",
      "payload_not_for_this_node", "prekey_not_held", "payload_unseal_failed", "invalid_payload",
    ])
  #expect(WorkerRefusal.sealedPayload(.notSealed).recovery == nil)
}

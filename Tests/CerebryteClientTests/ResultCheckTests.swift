import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The verdict on a job's result object (docs/cli.md, "Jobs"): verified only when the worker's signature checks out
// against the client's roster, for the job asked about and an attempt the job lists as that node's, by a node the
// client's own job spec was sealed to, whose grant covers that spec's class and labels.

private struct Results {
  let scene: ClientFleet
  let held: HeldRoster
  /// A diagnostic job the client signed, sealed to `mac-1`.
  let job: SealedJob

  init(nodeLabels: [String]? = nil) throws {
    scene = try ClientFleet()
    held = HeldRoster(head: scene.roster, checkpoint: nil)
    let requests = JobRequests(
      identity: SessionIdentity(id: ClientFleet.client, key: scene.clientKey), clock: scene.clock)
    job = try requests.job(
      Schedule(
        jobClass: DiagnosticTask.jobClass, nodeLabels: nodeLabels,
        resources: ResourceRequest(memoryBytes: 1 << 30),
        retrySafety: .idempotent, maxRuntimeSeconds: 30),
      payload: JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: 1, exitCode: 0))),
      prekeys: [try scene.fleet.publishedPrekey(for: Fleet.mac)], under: held)
  }

  var fleet: Fleet { scene.fleet }
  var jobID: String { job.jobID }

  func verdict(
    _ result: Data, of asked: String? = nil, spec: Data?? = nil,
    attempts: [(number: Int64, node: String)] = [(1, Fleet.mac)], under held: HeldRoster? = nil
  ) -> ResultVerdict {
    ResultCheck.verdict(
      on: result, of: asked ?? jobID, spec: spec ?? job.signed, submitter: ClientFleet.client,
      attempts: attempts, under: held ?? self.held)
  }

  func result(by node: String = Fleet.mac, job: String? = nil, attempt: Int64 = 1) throws -> Data {
    try fleet.result(job ?? jobID, attempt: attempt, outcome: .succeeded, by: node, exitCode: 0)
  }

  /// The client's roster with `change` applied to `mac-1`'s entry.
  func changingMac(_ change: (inout RosterDocument, Int) -> Void) throws -> HeldRoster {
    let next = try scene.successor(of: scene.roster) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.mac {
        change(&document, index)
      }
    }
    return HeldRoster(head: next, checkpoint: nil)
  }
}

@Test(.timeLimit(.minutes(1)))
func aResultTheWorkerSignedIsVerified() throws {
  let results = try Results()
  let verdict = results.verdict(try results.result())
  #expect(
    verdict
      == .verified(
        ResultBody(jobID: results.jobID, attempt: 1, outcome: .succeeded, exitCode: 0), node: Fleet.mac))
}

/// A result is kept long after its few minutes of validity: it is judged as of when it was signed.
@Test(.timeLimit(.minutes(1)))
func aResultLongPastItsExpiryIsStillVerified() throws {
  let results = try Results()
  let result = try results.result()
  results.fleet.clock.advance(by: 30 * 86_400)
  guard case .verified = results.verdict(result) else {
    Issue.record("not verified")
    return
  }
}

@Test(.timeLimit(.minutes(1)))
func aResultThatDoesNotCheckOutIsUnverified() throws {
  let results = try Results()
  let fleet = results.fleet
  let genuine = try results.result()
  var altered = genuine
  altered[altered.count - 1] ^= 0x01
  let jobID = results.jobID
  let body = try JSONEncoder().encode(ResultBody(jobID: jobID, attempt: 1, outcome: .succeeded, exitCode: 0))
  let cases: [(String, Data, [(number: Int64, node: String)])] = [
    ("altered", altered, [(1, Fleet.mac)]),
    ("garbage", Data("not a signed object".utf8), [(1, Fleet.mac)]),
    (
      "foreign key",
      try fleet.sign(
        .attemptResult, body: body, by: Fleet.mac, lifetime: 300,
        signingKey: try SoftwareCompositeSigningKey()), [(1, Fleet.mac)]
    ),
    ("another job", try results.result(job: String(repeating: "c", count: 64)), [(1, Fleet.mac)]),
    ("another node's attempt", genuine, [(1, Fleet.otherMac)]),
    ("another attempt", genuine, [(2, Fleet.mac)]),
    (
      "an operator device", try fleet.sign(.attemptResult, body: body, by: Fleet.laptop, lifetime: 300),
      [(1, Fleet.laptop)]
    ),
    (
      "the coordinator node",
      try fleet.sign(
        .attemptResult, body: body, by: ClientFleet.coordinator,
        lifetime: 300, signingKey: results.scene.coordinatorKey), [(1, ClientFleet.coordinator)]
    ),
    (
      "another object type",
      try fleet.sign(
        .attemptStart,
        body: try JSONEncoder().encode(
          AttemptReference(jobID: jobID, attempt: 1)), by: Fleet.mac), [(1, Fleet.mac)]
    ),
  ]
  for (name, result, attempts) in cases {
    guard case .unverified(let reason) = results.verdict(result, attempts: attempts) else {
      Issue.record("\(name) verified")
      continue
    }
    #expect(!reason.isEmpty, "\(name)")
  }
}

/// The client's roster decides: a node suspended since it signed is not trusted for it.
@Test(.timeLimit(.minutes(1)))
func aResultByANodeNoLongerActiveIsUnverified() throws {
  let results = try Results()
  let result = try results.result()
  let suspended = try results.scene.successor(of: results.scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.mac {
      document.identities[index].status = .suspended
    }
  }
  #expect(
    results.verdict(result, under: HeldRoster(head: suspended, checkpoint: nil))
      == .unverified("signer_not_active"))
}

/// The client judges a result against the job spec it signed itself, never against what the coordinator says the job
/// is: without its own record of the spec, nothing can be called verified.
@Test(.timeLimit(.minutes(1)))
func aResultIsVerifiedOnlyAgainstTheClientsOwnSpecOfTheJobAskedFor() throws {
  let results = try Results()
  let result = try results.result()
  #expect(results.verdict(result, spec: .some(nil)) == .unverified("job_spec_not_held"))
  let other = try Results()
  #expect(results.verdict(result, spec: other.job.signed) == .unverified("job_spec_mismatch"))
  // The client's own spec of the job, but as a coordinator could answer for another: the result names its own job.
  let elsewhere = try results.result(job: other.jobID)
  #expect(results.verdict(elsewhere) == .unverified("result_job_mismatch"))
}

/// A spec the client did not sign itself is no record of what it asked for.
@Test(.timeLimit(.minutes(1)))
func aSpecTheClientDidNotSignIsNoRecord() throws {
  let results = try Results()
  let foreign = try results.fleet.sign(
    .jobSpec,
    body: try JSONEncoder().encode(
      JobSpecBody(
        schedule: Schedule(
          jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
          retrySafety: .idempotent, maxRuntimeSeconds: 30),
        payload: Data())),
    by: Fleet.laptop, lifetime: 3600)
  let jobID = try SignedObject(parsing: foreign).contentHash.lowercaseHex
  let result = try results.result(job: jobID)
  #expect(results.verdict(result, of: jobID, spec: foreign) == .unverified("job_spec_not_submitters"))
}

/// The client reads its own spec's payload as canonical base64 (docs/spec/signed-object.md, "Conventions"): the same
/// box spelled any other way, in a spec the client signed, is no record of whom the job was sealed to. An extra `=`
/// spells a box of any length, and Foundation's `Data(base64Encoded:)` reads it as the box.
@Test(.timeLimit(.minutes(1)))
func aSpecWhosePayloadIsNotCanonicalBase64IsUnreadable() throws {
  let results = try Results()
  let body = try SignedObject(parsing: results.job.signed).body
  let payload = try StrictJSONBody.decode(JobSpecBody.self, from: body).payload
  let spelling = payload + "="
  let text = String(decoding: body, as: UTF8.self)
  let canonical = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
  #expect(text.contains(canonical))
  let respelled = try results.fleet.sign(
    .jobSpec,
    body: Data(
      text.replacingOccurrences(
        of: canonical, with: String(decoding: try JSONEncoder().encode(spelling), as: UTF8.self)
      ).utf8),
    by: ClientFleet.client, lifetime: 3600, signingKey: results.scene.clientKey)
  let jobID = try SignedObject(parsing: respelled).contentHash.lowercaseHex
  let result = try results.result(job: jobID)
  #expect(results.verdict(result, of: jobID, spec: respelled) == .unverified("job_spec_unreadable"))
}

/// Only a node the job was sealed to could have opened it, and only one whose grant covers the job could run it.
@Test(.timeLimit(.minutes(1)))
func aResultIsVerifiedOnlyFromARecipientWhoseGrantCoversTheJob() throws {
  let results = try Results()
  #expect(results.job.recipients == [Fleet.mac])
  let byOther = try results.result(by: Fleet.otherMac)
  #expect(results.verdict(byOther, attempts: [(1, Fleet.otherMac)]) == .unverified("signer_not_a_recipient"))

  let otherClass = try results.changingMac { document, index in
    document.roles.append(
      RosterRole(
        name: "other-worker", builtin: false,
        grants: [
          Grant(
            permission: "node.jobs.run", scope: GrantScope(jobClasses: ["other.class"]), condition: .none),
          Grant(permission: "node.results.report", scope: GrantScope(), condition: .none),
        ]))
    document.identities[index].bindings = [RoleBinding(role: "other-worker", scope: nil, expires: nil)]
  }
  guard case .unverified(let reason) = results.verdict(try results.result(), under: otherClass) else {
    Issue.record("a result outside the node's grant verified")
    return
  }
  #expect(reason != "signer_not_a_recipient")
}

/// A job that asks for labels is run only by a node that holds them all.
@Test(.timeLimit(.minutes(1)))
func aResultIsVerifiedOnlyFromANodeWithTheLabelsTheJobAsksFor() throws {
  let results = try Results(nodeLabels: ["macos"])
  #expect(results.job.recipients == [Fleet.mac])
  guard case .verified = results.verdict(try results.result()) else {
    Issue.record("not verified")
    return
  }
  let relabeled = try results.changingMac { document, index in
    document.identities[index].labels = ["apple-silicon"]
  }
  #expect(results.verdict(try results.result(), under: relabeled) == .unverified("labels_not_matched"))
}

/// Every object carries the epoch it was signed under, and nothing below the roster's epoch verifies: after an epoch
/// change, a result signed before it, and a job spec, read unverified.
@Test(.timeLimit(.minutes(1)))
func aResultSignedBeforeAnEpochChangeIsUnverified() throws {
  let results = try Results()
  let result = try results.result()
  let next = try results.scene.successor(of: results.scene.roster) { $0.epoch += 1 }
  #expect(
    results.verdict(result, under: HeldRoster(head: next, checkpoint: nil)) == .unverified("stale_epoch"))
}

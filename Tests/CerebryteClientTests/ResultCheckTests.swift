import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The verdict on a job's result object (docs/cli.md, "status"): verified only when the worker's signature checks out
// against the client's roster, for this job and an attempt the job lists as that node's.

private let jobID = String(repeating: "b", count: 64)

private struct Results {
  let scene: ClientFleet
  let held: HeldRoster

  init() throws {
    scene = try ClientFleet()
    held = HeldRoster(head: scene.roster, checkpoint: nil)
  }

  var fleet: Fleet { scene.fleet }

  func verdict(
    _ result: Data, of job: String = jobID, attempts: [(number: Int64, node: String)] = [(1, Fleet.mac)],
    under held: HeldRoster? = nil
  ) -> ResultVerdict {
    ResultCheck.verdict(on: result, of: job, attempts: attempts, under: held ?? self.held)
  }

  func result(by node: String = Fleet.mac, job: String = jobID, attempt: Int64 = 1) throws -> Data {
    try fleet.result(job, attempt: attempt, outcome: .succeeded, by: node, exitCode: 0)
  }
}

@Test(.timeLimit(.minutes(1)))
func aResultTheWorkerSignedIsVerified() throws {
  let results = try Results()
  let verdict = results.verdict(try results.result())
  #expect(
    verdict
      == .verified(ResultBody(jobID: jobID, attempt: 1, outcome: .succeeded, exitCode: 0), node: Fleet.mac))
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

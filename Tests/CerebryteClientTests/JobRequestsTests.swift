import CerebryteJobs
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The client's own requests (docs/cli.md, "submit"): a job sealed only to prekeys its roster vouches for, signed by
// its key under the roster held; a cancel; a directory request. Each is refused here when every worker would refuse
// it, and when only a touch on the device could allow it.

private struct Requests {
  let scene: ClientFleet
  let held: HeldRoster
  let requests: JobRequests

  init(scene: ClientFleet? = nil, roster: VerifiedRoster? = nil) throws {
    let scene = try scene ?? ClientFleet()
    self.scene = scene
    held = HeldRoster(head: roster ?? scene.roster, checkpoint: nil)
    requests = JobRequests(
      identity: SessionIdentity(id: ClientFleet.client, key: scene.clientKey), clock: scene.clock)
  }

  static let diagnostic = Schedule(
    jobClass: DiagnosticTask.jobClass, resources: ResourceRequest(memoryBytes: 1 << 30),
    retrySafety: .sideEffects, maxRuntimeSeconds: 30)

  static func payload(runSeconds: Int64 = 7, exitCode: Int64 = 3) -> JobPayload {
    JobPayload(task: .diagnostic(DiagnosticTask(runSeconds: runSeconds, exitCode: exitCode)))
  }

  func worker(_ node: String = Fleet.mac) -> WorkerVerifier {
    WorkerVerifier(
      roster: held.head, highestEpochSeen: held.highestEpochSeen, node: node, clock: scene.clock,
      replayStore: InMemoryReplayStore())
  }
}

/// A prekey of `node` signed by a key the roster does not list for it.
private func forgedPrekey(for node: String, in fleet: Fleet) throws -> Data {
  try fleet.sign(
    .prekey,
    body: try JSONEncoder().encode(PrekeyBody(publicKey: try PrekeyPrivateKey().publicKeyRepresentation)),
    by: node, issuedAt: Fleet.start, lifetime: 86_400, audience: RosterVerifier.audience,
    signingKey: try SoftwareCompositeSigningKey())
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aJobIsSealedToTheNodesWhosePrekeysVerifyAndTheirWorkerAdmitsIt() throws {
  let scene = try Requests()
  let prekeyID = UUID()
  let genuine = try scene.scene.fleet.publishedPrekey(for: Fleet.mac, uniqueID: prekeyID)
  // Signed by a key the roster does not list for the node, as a hostile coordinator might serve.
  let forged = try forgedPrekey(for: Fleet.otherMac, in: scene.scene.fleet)
  let job = try scene.requests.job(
    Requests.diagnostic, payload: Requests.payload(), prekeys: [genuine, forged], under: scene.held)
  #expect(job.recipients == [Fleet.mac])
  #expect(job.refused == [DirectoryPrekeys.Refused(node: Fleet.otherMac, reason: "invalid_signature")])
  #expect(job.leftOut.contains(RecipientSelection.LeftOut(node: Fleet.otherMac, reason: .noValidPrekey)))
  #expect(!job.leftOut.contains { $0.node == Fleet.mac })

  let key = try Fleet.prekeyKey(for: Fleet.mac)
  let admitted = try scene.worker().admit(
    jobID: job.jobID, attempt: 1, spec: job.signed, history: .none,
    privateKey: { $0 == prekeyID ? key : nil })
  #expect(admitted.submitter == ClientFleet.client)
  #expect(admitted.schedule.retrySafety == .sideEffects)
  #expect(admitted.schedule.maxRuntimeSeconds == 30)
  #expect(admitted.payload.task == .diagnostic(DiagnosticTask(runSeconds: 7, exitCode: 3)))
  let object = try SignedObject(parsing: job.signed)
  #expect(object.header.signer == .rosterKey(ClientFleet.client))
  #expect(object.header.rosterVersion == 2)
  #expect(object.header.expiresAt - object.header.issuedAt == JobRequests.jobLifetime)
  #expect(job.jobID == object.contentHash.lowercaseHex)
  // The other node cannot open it.
  #expect(throws: (any Error).self) {
    try scene.worker(Fleet.otherMac).admit(
      jobID: job.jobID, attempt: 1, spec: job.signed, history: .none, privateKey: { _ in key })
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aJobNoNodeCouldOpenIsNotSigned() throws {
  let scene = try Requests()
  let forged = try forgedPrekey(for: Fleet.mac, in: scene.scene.fleet)
  for prekeys in [[], [forged], [Data("not a prekey".utf8)]] {
    #expect(throws: JobRequestError.notSealed(.noRecipients)) {
      try scene.requests.job(
        Requests.diagnostic, payload: Requests.payload(), prekeys: prekeys, under: scene.held)
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aJobEveryWorkerWouldRefuseIsNotSigned() throws {
  let scene = try Requests()
  let prekeys = [try scene.scene.fleet.publishedPrekey(for: Fleet.mac)]
  var noRuntime = Requests.diagnostic
  noRuntime.maxRuntimeSeconds = 0
  var noMemory = Requests.diagnostic
  noMemory.resources = ResourceRequest(memoryBytes: 0)
  let refused: [(Schedule, JobPayload)] = [
    (Requests.diagnostic, Requests.payload(runSeconds: 86_401)),
    (Requests.diagnostic, Requests.payload(exitCode: 256)),
    (noRuntime, Requests.payload()),
    (noMemory, Requests.payload()),
  ]
  for (schedule, payload) in refused {
    #expect {
      try scene.requests.job(schedule, payload: payload, prekeys: prekeys, under: scene.held)
    } throws: { error in
      guard case .invalidJob = error as? JobRequestError else { return false }
      return true
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aCancelVerifiesAtTheWorkerAndABadJobIDIsNotSigned() throws {
  let scene = try Requests()
  let jobID = String(repeating: "a", count: 64)
  let cancel = try scene.requests.cancel(jobID, under: scene.held)
  let accepted = try scene.worker().checkCancel(
    cancel, for: CancelTarget(jobID: jobID, submitter: ClientFleet.client, jobClass: DiagnosticTask.jobClass))
  #expect(!accepted.isRedelivery)
  let header = try SignedObject(parsing: cancel).header
  #expect(header.expiresAt - header.issuedAt == JobRequests.cancelLifetime)
  #expect(header.audience == "workers")
  for bad in ["", String(repeating: "A", count: 64), String(repeating: "a", count: 63), "../jobs"] {
    #expect(throws: JobRequestError.invalidJobID) { try scene.requests.cancel(bad, under: scene.held) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aDirectoryRequestIsSignedByTheClientForTheCoordinator() throws {
  let scene = try Requests()
  let request = try SignedObject(parsing: try scene.requests.directoryRequest(under: scene.held))
  #expect(request.header.objectType == .directoryRequest)
  #expect(request.header.signer == .rosterKey(ClientFleet.client))
  #expect(request.header.audience == "coordinator")
  #expect(request.header.expiresAt - request.header.issuedAt == 120)
  #expect(request.header.rosterVersion == 2)
  #expect(request.body == Data("{}".utf8))
}

/// The client has no presence key: a request its grant allows only with a touch is refused before it is signed.
@Test(.timeLimit(.minutes(1)), .diagRecorded)
func aRequestOnlyATouchWouldAllowIsRefusedLocally() throws {
  let base = try ClientFleet()
  let touched = try base.successor(of: base.roster) { document in
    document.roles.append(
      RosterRole(
        name: "touch-submit", builtin: false,
        grants: ["jobs.submit", "jobs.cancel"].map {
          Grant(permission: $0, scope: GrantScope(), condition: .device)
        }))
    for index in document.identities.indices where document.identities[index].id == ClientFleet.client {
      document.identities[index].bindings = [RoleBinding(role: "touch-submit", scope: nil, expires: nil)]
    }
  }
  let scene = try Requests(scene: base, roster: touched)
  let prekeys = [try base.fleet.publishedPrekey(for: Fleet.mac)]
  #expect(throws: JobRequestError.presenceRequired) {
    try scene.requests.job(
      Requests.diagnostic, payload: Requests.payload(), prekeys: prekeys, under: scene.held)
  }
  #expect(throws: JobRequestError.presenceRequired) {
    try scene.requests.cancel(String(repeating: "a", count: 64), under: scene.held)
  }
  #expect(JobRequestError.presenceRequired.reason == "presence_required")
}

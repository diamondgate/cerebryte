import CerebryteAPI
import CerebryteJobs
import CerebryteProtocol
import CerebryteQueue
import CerebryteSession
import CerebryteTestSupport
import Foundation
import HummingbirdTesting
import Testing
import Yams

@testable import CerebryteCoordinator

// Whether the grants an operation's `x-cerebryte-authz` says are enforced are enforced
// (docs/permissions.md). Every operation the coordinator verifies, enforced as `full` or `coordinator-grants`,
// refuses an identity with no bindings, and one bound to every permission but the declared one; and where the
// declared permission has scopes, a grant of it scoped to an unrelated class does not reach the job. Operations
// only other verifiers check, such as a job spec the workers check, are tested where those verifiers are.

/// An operation the spec says the coordinator enforces grants on: one it lists the coordinator as verifying.
private struct EnforcedOperation {
  let id: String
  let permission: Permission
  let hasScopes: Bool
}

private func operationsEnforcingGrants() throws -> [EnforcedOperation] {
  let specURL = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
  let spec = try #require(try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
  let paths = try #require(spec["paths"] as? [String: [String: Any]])
  var found: [EnforcedOperation] = []
  for operation in paths.values.flatMap(\.values) {
    guard let operation = operation as? [String: Any], let id = operation["operationId"] as? String,
      let authz = operation["x-cerebryte-authz"] as? [String: Any],
      ["full", "coordinator-grants"].contains(authz["enforced"] as? String),
      (authz["verifiers"] as? [String])?.contains("coordinator") == true,
      // Publishing rosters and prekeys, and the session operations, rest on the object's own signature rule or on
      // the session, tested with their APIs.
      let name = authz["permission"] as? String,
      !["public", "roster-signers", "prekey-signers", "handshake-signers", "session-peer"].contains(name)
    else { continue }
    let permission = try #require(Permission.catalog.first { $0.name == name }, "\(id): \(name)")
    let scopes = authz["scopes"] as? [String] ?? []
    found.append(EnforcedOperation(id: id, permission: permission, hasScopes: !scopes.isEmpty))
  }
  return found.sorted { $0.id < $1.id }
}

/// What a request came to: its status and reason, the jobs a listing returned, the replies a heartbeat got.
private struct Outcome: Equatable {
  var status: Int
  var reason: String? = nil
  var listed: [String]? = nil
  var replies: [String]? = nil
}

/// A coordinator holding a running job and an offered one, both submitted by the laptop and placed on the mac.
private struct Scene {
  let coordinator: Coordinator
  let running: String
  let offered: String

  var fleet: Fleet { coordinator.fleet }

  /// Who makes each operation's request.
  static func subject(of operation: String) -> String {
    [
      "listJobs", "getJob", "cancelJob", "getSchedulingTuning", "setSchedulingTuning", "readDirectory",
      "getMetrics", "getMetricsText", "getNodeMetricsReport",
    ].contains(operation) ? Fleet.laptop : Fleet.mac
  }

  /// Sets up the scene, binds the operation's subject to a role of `grants` only, and makes the request.
  static func outcome(of operation: String, grants: [Grant]) async throws -> Outcome {
    let coordinator = try Coordinator()
    let fleet = coordinator.fleet
    return try await coordinator.application().testInSession { client in
      let running = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self).job_id
      _ = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
      await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
      _ = try await client.post("/attempts/claim", try fleet.claim())
      _ = try await client.post("/jobs/\(running)/attempts/1/start", try fleet.start(running, attempt: 1))
      let offered = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self).job_id
      _ = try await client.post("/attempts/claim", try fleet.claim())
      let subject = Self.subject(of: operation)
      let rebound = try fleet.successor(of: fleet.roster) { document in
        document.roles.append(RosterRole(name: "under-test", builtin: false, grants: grants))
        for index in document.identities.indices where document.identities[index].id == subject {
          document.identities[index].bindings =
            grants.isEmpty ? [] : [RoleBinding(role: "under-test", scope: nil, expires: nil)]
        }
      }
      coordinator.roster.replace(with: RosterHolder.Trust(roster: rebound, highestEpochSeen: 1))
      let scene = Scene(coordinator: coordinator, running: running, offered: offered)
      return try await scene.request(operation, through: client)
    }
  }

  private func request(_ operation: String, through client: some TestClientProtocol) async throws -> Outcome {
    let api = coordinator.api()
    func signed(_ uri: String, _ object: Data) async throws -> Outcome {
      let response = try await client.post(uri, object)
      var outcome = Outcome(status: Int(response.status.code), reason: response.problem?.reason)
      if uri == "/nodes/heartbeat", response.status == .ok {
        outcome.replies = try response.json(HeartbeatBody.self).attempts.map(\.status)
      }
      return outcome
    }
    func asLaptop<Output>(_ output: () async throws -> Output) async throws -> Output {
      try await RequestPrincipal.$current.withValue(Fleet.laptop) { try await output() }
    }
    switch operation {
    case "listJobs":
      let output = try await asLaptop { try await api.listJobs(.init(query: .init(limit: 10))) }
      if case .default(let status, let problem) = output {
        return Outcome(status: status, reason: try problem.body.json.reason)
      }
      return Outcome(status: 200, listed: try output.ok.body.json.jobs.map(\.job_id))
    case "getJob":
      let output = try await asLaptop { try await api.getJob(.init(path: .init(jobId: running))) }
      guard case .default(let status, let problem) = output else { return Outcome(status: 200) }
      return Outcome(status: status, reason: try problem.body.json.reason)
    case "cancelJob": return try await signed("/jobs/\(running)/cancel", try fleet.cancel(running))
    case "claimJob": return try await signed("/attempts/claim", try fleet.claim())
    case "startAttempt":
      return try await signed("/jobs/\(offered)/attempts/1/start", try fleet.start(offered, attempt: 1))
    case "reportAttemptResult":
      return try await signed(
        "/jobs/\(running)/attempts/1/result", try fleet.result(running, attempt: 1, outcome: .succeeded))
    case "reportHeartbeat":
      return try await signed(
        "/nodes/heartbeat", try fleet.heartbeat(running: [AttemptReference(jobID: offered, attempt: 1)]))
    case "reportNodeMetrics":
      let response = try await client.put("/nodes/metrics", try fleet.nodeMetrics())
      return Outcome(status: Int(response.status.code), reason: response.problem?.reason)
    case "readDirectory": return try await signed("/directory", try fleet.directoryRequest())
    case "getSchedulingTuning":
      let output = try await asLaptop { try await api.getSchedulingTuning(.init()) }
      guard case .default(let status, let problem) = output else { return Outcome(status: 200) }
      return Outcome(status: status, reason: try problem.body.json.reason)
    case "getMetrics":
      let output = try await asLaptop { try await api.getMetrics(.init()) }
      guard case .default(let status, let problem) = output else { return Outcome(status: 200) }
      return Outcome(status: status, reason: try problem.body.json.reason)
    case "getMetricsText":
      let output = try await asLaptop { try await api.getMetricsText(.init()) }
      guard case .default(let status, let problem) = output else { return Outcome(status: 200) }
      return Outcome(status: status, reason: try problem.body.json.reason)
    case "getNodeMetricsReport":
      let output = try await asLaptop {
        try await api.getNodeMetricsReport(.init(path: .init(nodeId: Fleet.mac)))
      }
      guard case .default(let status, let problem) = output else { return Outcome(status: 200) }
      return Outcome(status: status, reason: try problem.body.json.reason)
    case "setSchedulingTuning":
      // With the laptop's presence signature, which the permission's `device` floor needs.
      let response = try await client.put("/scheduling/tuning", try fleet.tuning())
      return Outcome(status: Int(response.status.code), reason: response.problem?.reason)
    default: throw OperationMissing(operation: operation)
    }
  }
}

/// An enforced operation the table has no request for.
private struct OperationMissing: Error {
  let operation: String
}

private func grant(_ permission: Permission, _ scope: GrantScope = GrantScope()) -> Grant {
  Grant(permission: permission.name, scope: scope, condition: .none)
}

/// Every cataloged permission the subject of `operation` may be bound to, each unrestricted.
private func everyGrant(for operation: String) -> [Grant] {
  let kind: IdentityKind = Scene.subject(of: operation) == Fleet.mac ? .node : .operatorDevice
  return Permission.catalog.filter { $0.boundTo.allows(kind) }.map { grant($0) }
}

@Test(.timeLimit(.minutes(1))) func everyOperationEnforcingGrantsRefusesAnIdentityWithoutThePermission()
  async throws
{
  for operation in try operationsEnforcingGrants() {
    let unbound = try await Scene.outcome(of: operation.id, grants: [])
    #expect(unbound == Outcome(status: 403, reason: "permission_not_granted"), "\(operation.id) unbound")
    let allButIt = everyGrant(for: operation.id).filter { $0.permission != operation.permission.name }
    let others = try await Scene.outcome(of: operation.id, grants: allButIt)
    #expect(others == Outcome(status: 403, reason: "permission_not_granted"), "\(operation.id) others")
  }
}

/// A grant of the declared permission scoped to a class the jobs are not: the request reaches no job. A read,
/// cancel or start of one is refused; a listing leaves it out; a claim finds no work; and a heartbeat that
/// lists an offer withdraws it, under `node.jobs.run`.
@Test(.timeLimit(.minutes(1))) func everyScopedOperationIsCheckedAgainstTheJobsClass() async throws {
  let outOfScope = Outcome(status: 403, reason: "out_of_scope")
  let expected: [String: (Permission, Outcome)] = [
    "listJobs": (.jobsStatusRead, Outcome(status: 200, listed: [])),
    "getJob": (.jobsStatusRead, outOfScope),
    "cancelJob": (.jobsCancel, outOfScope),
    "claimJob": (.nodeJobsRun, Outcome(status: 204)),
    "startAttempt": (.nodeJobsRun, outOfScope),
    "reportHeartbeat": (.nodeJobsRun, Outcome(status: 200, replies: ["withdrawn"])),
  ]
  let scoped = Set(try operationsEnforcingGrants().filter(\.hasScopes).map(\.id))
  #expect(scoped.isSubset(of: Set(expected.keys)), "every operation with scopes needs a row")
  for (operation, (permission, outcome)) in expected.sorted(by: { $0.key < $1.key }) {
    let grants =
      everyGrant(for: operation).filter { $0.permission != permission.name }
      + [grant(permission, GrantScope(jobClasses: ["unrelated"]))]
    #expect(try await Scene.outcome(of: operation, grants: grants) == outcome, "\(operation)")
  }
}

/// The same requests with every grant unrestricted reach the job, so the rows above fail for their scope alone.
@Test(.timeLimit(.minutes(1))) func theScopedRequestsReachTheJobWithUnrestrictedGrants() async throws {
  let node = everyGrant(for: "startAttempt")
  let laptop = everyGrant(for: "getJob")
  #expect(try await Scene.outcome(of: "startAttempt", grants: node).status == 200)
  #expect(try await Scene.outcome(of: "reportHeartbeat", grants: node).replies == ["started"])
  #expect(try await Scene.outcome(of: "getJob", grants: laptop).status == 200)
  #expect(try await Scene.outcome(of: "cancelJob", grants: laptop).status == 200)
  #expect(try await Scene.outcome(of: "listJobs", grants: laptop).listed?.count == 2)
}

/// The tuning operations, unscoped, answer with every grant: the refusals above are for the permission alone.
@Test(.timeLimit(.minutes(1))) func theTuningOperationsAnswerWithTheirGrants() async throws {
  let laptop = everyGrant(for: "setSchedulingTuning")
  #expect(try await Scene.outcome(of: "setSchedulingTuning", grants: laptop) == Outcome(status: 200))
  #expect(try await Scene.outcome(of: "getSchedulingTuning", grants: laptop) == Outcome(status: 200))
}

/// The metrics reads, unscoped, answer with every grant: the refusals above are for `metrics.read` alone.
@Test(.timeLimit(.minutes(1))) func theMetricsReadsAnswerWithTheirGrant() async throws {
  let laptop = everyGrant(for: "getMetrics")
  #expect(try await Scene.outcome(of: "getMetrics", grants: laptop) == Outcome(status: 200))
  #expect(try await Scene.outcome(of: "getMetricsText", grants: laptop) == Outcome(status: 200))
}

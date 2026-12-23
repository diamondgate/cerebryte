import CerebryteAPI
import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Hummingbird
import HummingbirdTesting
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

@Test(.timeLimit(.minutes(1))) func aJobRunsThroughTheAPIWithExactSignedBytes() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let spec = try fleet.jobSpec()
  try await coordinator.application().test(.router) { client in
    let submitted = try await client.post("/jobs", spec)
    #expect(submitted.status == .created)
    let job = try submitted.json(JobBody.self)
    #expect(job.state == "queued")
    #expect(job.submitter == Fleet.laptop)

    let again = try await client.post("/jobs", spec)
    #expect(again.status == .ok)
    #expect(try again.json(JobBody.self).job_id == job.job_id)

    let heartbeat = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(heartbeat.status == .ok)
    #expect(try heartbeat.json(HeartbeatBody.self).attempts.isEmpty)
    #expect(try heartbeat.json(HeartbeatBody.self).maximum_claim_wait_seconds == 25)
    await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)

    let claimed = try await client.post("/attempts/claim", try fleet.claim())
    #expect(claimed.status == .ok)
    let assignment = try claimed.json(AssignmentBody.self)
    #expect(assignment.job_id == job.job_id)
    // The vendor media type passed through as raw bytes, both ways.
    #expect(Data(base64Encoded: assignment.job_spec) == spec)

    let started = try await client.post(
      "/jobs/\(job.job_id)/attempts/1/start", try fleet.start(job.job_id, attempt: 1))
    #expect(started.status == .ok)
    #expect(try started.json(JobBody.self).state == "running")

    let result = try fleet.result(job.job_id, attempt: 1, outcome: .succeeded, exitCode: 0)
    let reported = try await client.post("/jobs/\(job.job_id)/attempts/1/result", result)
    #expect(reported.status == .ok)
    let finished = try reported.json(JobBody.self)
    #expect(finished.state == "succeeded")
    #expect(finished.result_object.flatMap { Data(base64Encoded: $0) } == result)
    #expect(finished.history.map(\.to_state) == ["queued", "assigned", "running", "succeeded"])
  }
}

@Test(.timeLimit(.minutes(1))) func cancelAndHeartbeatStopsGoThroughTheAPI() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    let job = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self)
    _ = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    _ = try await client.post("/attempts/claim", try fleet.claim())
    _ = try await client.post("/jobs/\(job.job_id)/attempts/1/start", try fleet.start(job.job_id, attempt: 1))
    let cancel = try fleet.cancel(job.job_id)
    let canceled = try await client.post("/jobs/\(job.job_id)/cancel", cancel)
    #expect(canceled.status == .ok)
    #expect(try canceled.json(JobBody.self).state == "cancel_requested")

    let heartbeat = try await client.post(
      "/nodes/heartbeat", try fleet.heartbeat(running: [AttemptReference(jobID: job.job_id, attempt: 1)]))
    let reply = try #require(try heartbeat.json(HeartbeatBody.self).attempts.first)
    #expect(reply.job_id == job.job_id)
    #expect(reply.status == "stop")
    #expect(reply.reason == "canceled")
    #expect(reply.cancel_object.flatMap { Data(base64Encoded: $0) } == cancel)
  }
}

@Test(.timeLimit(.minutes(1))) func aClaimWithNoWorkAnswersNoContent() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    _ = try await client.post("/nodes/heartbeat", try coordinator.fleet.heartbeat())
    let claimed = try await client.post("/attempts/claim", try coordinator.fleet.claim())
    #expect(claimed.status == .noContent)
  }
}

@Test(.timeLimit(.minutes(1))) func aLongPollIsAnsweredWhenWorkArrives() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    _ = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    let claim = try fleet.claim(waitSeconds: 25)
    let claimed = Task { try await client.post("/attempts/claim", claim) }
    try await eventually { await coordinator.queue.waitingClaims == 1 }
    let job = try await client.post("/jobs", try fleet.jobSpec()).json(JobBody.self)
    let response = try await value(of: claimed)
    #expect(response.status == .ok)
    #expect(try response.json(AssignmentBody.self).job_id == job.job_id)
  }
}

// MARK: Refusals and their status codes

@Test(.timeLimit(.minutes(1))) func refusalsCarryTheirStatusAndStableReason() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let jobID = String(repeating: "a", count: 64)
  try await coordinator.application().test(.router) { client in
    let cases: [(String, Data, HTTPResponse.Status, String)] = [
      ("/jobs", Data("junk".utf8), .badRequest, "malformed"),
      ("/jobs", try fleet.jobSpec(by: Fleet.mac), .forbidden, "wrong_identity_kind"),
      (
        "/jobs",
        try fleet.sign(.jobSpec, body: Data("{}".utf8), by: Fleet.laptop, signingKey: fleet.key(Fleet.agent)),
        .unauthorized, "invalid_signature"
      ),
      (
        "/jobs", try fleet.sign(.jobSpec, body: Data("{}".utf8), by: Fleet.laptop), .badRequest,
        "malformed_body"
      ),
      ("/jobs/\(jobID)/cancel", try fleet.cancel(jobID), .notFound, "not_found"),
      (
        "/jobs/\(jobID)/cancel", try fleet.cancel(String(repeating: "b", count: 64)), .badRequest,
        "path_body_mismatch"
      ),
      ("/attempts/claim", try fleet.claim(), .conflict, "heartbeat_required"),
    ]
    for (uri, object, status, reason) in cases {
      let response = try await client.post(uri, object)
      #expect(response.status == status, "\(reason)")
      #expect(response.problem?.reason == reason)
      #expect(response.headers[.retryAfter] == nil)
    }
    let heartbeat = try fleet.heartbeat()
    _ = try await client.post("/nodes/heartbeat", heartbeat)
    let replayed = try await client.post("/nodes/heartbeat", heartbeat)
    #expect(replayed.status == .conflict)
    #expect(replayed.problem?.reason == "replayed")
  }
}

@Test(.timeLimit(.minutes(1))) func anAgentOverItsQueuedLimitIsTooManyRequests() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    for _ in 0..<20 { _ = try await client.post("/jobs", try coordinator.fleet.jobSpec(by: Fleet.agent)) }
    let refused = try await client.post("/jobs", try coordinator.fleet.jobSpec(by: Fleet.agent))
    #expect(refused.status == .tooManyRequests)
    #expect(refused.problem?.reason == "quota_exceeded")
  }
}

@Test(.timeLimit(.minutes(1))) func withoutARosterSignedRequestsAreUnavailableWithRetryAfter() async throws {
  let coordinator = try Coordinator(roster: RosterHolder(fleet: try Fleet().fleetTrust))
  try await coordinator.application().test(.router) { client in
    let response = try await client.post("/jobs", try coordinator.fleet.jobSpec())
    #expect(response.status == .serviceUnavailable)
    #expect(response.problem?.reason == "roster_unavailable")
    #expect(response.headers[.retryAfter] == "5")
  }
}

@Test(.timeLimit(.minutes(1))) func bodiesOverTheLimitAreRefusedBeforeVerification() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    let large = try await client.post("/jobs", Data(repeating: 0, count: (1 << 20) + 1))
    #expect(large.status == .contentTooLarge)
    #expect(large.problem?.reason == "body_too_large")
    let heartbeat = try await client.post("/nodes/heartbeat", Data(repeating: 0, count: (64 << 10) + 1))
    #expect(heartbeat.status == .contentTooLarge)
    // Exactly at the limit is read, then refused for what it is.
    let atLimit = try await client.post("/nodes/heartbeat", Data(repeating: 0, count: 64 << 10))
    #expect(atLimit.problem?.reason == "malformed")
  }
}

@Test(.timeLimit(.minutes(1))) func otherMediaTypesAreRefused() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    let response = try await client.post(
      "/jobs", try coordinator.fleet.jobSpec(), mediaType: "application/json")
    #expect(response.status == .unsupportedMediaType)
    #expect(
      try await coordinator.queue.jobs(for: Fleet.laptop, state: nil, band: nil, limit: 10, cursor: nil).jobs
        .isEmpty)
  }
}

// MARK: Reads

@Test(.timeLimit(.minutes(1))) func readsWithoutASessionAreRefused() async throws {
  let coordinator = try Coordinator()
  try await coordinator.application().test(.router) { client in
    let job = try await client.post("/jobs", try coordinator.fleet.jobSpec()).json(JobBody.self)
    for uri in ["/jobs/\(job.job_id)", "/jobs", "/scheduling/tuning"] {
      let response = try await client.execute(uri: uri, method: .get)
      #expect(response.status == .unauthorized)
      #expect(response.problem?.reason == "session_required")
    }
  }
}

@Test(.timeLimit(.minutes(1))) func readsAnswerTheSessionsPrincipalOwnJobsOnly() async throws {
  let coordinator = try Coordinator()
  let api = coordinator.api()
  guard case .created(let mine) = try await coordinator.queue.submit(try coordinator.fleet.jobSpec()),
    case .created(let theirs) = try await coordinator.queue.submit(
      try coordinator.fleet.jobSpec(by: Fleet.agent))
  else { throw CoordinatorTestError.notCreated }

  try await RequestPrincipal.$current.withValue(Fleet.laptop) {
    let found = try await api.getJob(.init(path: .init(jobId: mine.jobID)))
    #expect(try found.ok.body.json.job_id == mine.jobID)
    let hidden = try await api.getJob(.init(path: .init(jobId: theirs.jobID)))
    guard case .default(let status, let problem) = hidden else { throw CoordinatorTestError.unexpected }
    #expect(status == 404)
    #expect(try problem.body.json.reason == "not_found")

    let page = try await api.listJobs(.init(query: .init(limit: 10)))
    #expect(try page.ok.body.json.jobs.map(\.job_id) == [mine.jobID])
    let filtered = try await api.listJobs(.init(query: .init(state: .running)))
    #expect(try filtered.ok.body.json.jobs.isEmpty)
    let badLimit = try await api.listJobs(.init(query: .init(limit: 0)))
    guard case .default(400, _) = badLimit else { throw CoordinatorTestError.unexpected }
  }
}

/// Job ids are compared exactly: the same hex digits in uppercase name no job.
@Test(.timeLimit(.minutes(1))) func anUppercaseJobIDIsNotTheSameJob() async throws {
  let coordinator = try Coordinator()
  let api = coordinator.api()
  guard case .created(let job) = try await coordinator.queue.submit(try coordinator.fleet.jobSpec())
  else { throw CoordinatorTestError.notCreated }

  try await RequestPrincipal.$current.withValue(Fleet.laptop) {
    let answer = try await api.getJob(.init(path: .init(jobId: job.jobID.uppercased())))
    guard case .default(let status, let problem) = answer else { throw CoordinatorTestError.unexpected }
    #expect(status == 404)
    #expect(try problem.body.json.reason == "not_found")
  }
}

@Test(.timeLimit(.minutes(1))) func aRequestTheGrantsDoNotAllowIsForbiddenWithTheDenialReason() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application().test(.router) { client in
    let created = try await client.post("/jobs", try fleet.jobSpec())
    let job = try created.json(JobBody.self)
    let withoutCancel = try fleet.successor(of: fleet.roster) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
        document.identities[index].bindings = []
      }
    }
    coordinator.roster.replace(with: RosterHolder.Trust(roster: withoutCancel, highestEpochSeen: 1))
    let response = try await client.post("/jobs/\(job.job_id)/cancel", try fleet.cancel(job.job_id))
    #expect(response.status == .forbidden)
    #expect(response.problem?.reason == "permission_not_granted")
  }
}

// MARK: Tuning

@Test(.timeLimit(.minutes(1))) func aTuningIsAppliedAndReadThroughTheAPI() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
  coordinator.roster.replace(with: RosterHolder.Trust(roster: bounded, highestEpochSeen: 1))
  var settings = SchedulingSettings()
  settings.offerTimeoutSeconds = 90
  settings.retryBackoffSeconds = [10, 60]
  let object = try fleet.tuning(settings)
  try await coordinator.application().test(.router) { client in
    let tuned = try await client.put("/scheduling/tuning", object)
    #expect(tuned.status == .ok)
    let policy = try tuned.json(SchedulingPolicyBody.self)
    #expect(policy.roster_version == 2)
    #expect(policy.effective["offer_timeout_seconds"] == .number(90))
    #expect(policy.effective["retry_backoff_seconds"] == .numbers([10, 60]))
    #expect(policy.effective["queued_limit"] == .number(20))
    #expect(policy.effective.count == 12)
    let tuning = try #require(policy.tuning)
    #expect(tuning.signer == Fleet.laptop)
    #expect(Data(base64Encoded: tuning.object) == object)
    // The content hash goes into the next tuning's previous_hash as it is.
    let previous = try #require(Data(base64Encoded: tuning.content_hash))
    let next = try await client.put("/scheduling/tuning", try fleet.tuning(previous: previous))
    #expect(try next.json(SchedulingPolicyBody.self).effective["offer_timeout_seconds"] == .number(60))

    let heartbeat = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(try heartbeat.json(HeartbeatBody.self).maximum_claim_wait_seconds == 25)

    try await RequestPrincipal.$current.withValue(Fleet.laptop) {
      let read = try await coordinator.api().getSchedulingTuning(.init())
      let body = try read.ok.body.json
      #expect(body.tuning.map { Data($0.content_hash.data) } != previous)
      #expect(body.bounds?.retry_backoff_seconds?.max_steps == 3)
      #expect(body.effective.offer_timeout_seconds == 60)
    }
  }
}

@Test(.timeLimit(.minutes(1))) func tuningRefusalsCarryTheirStatusAndReason() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  var settings = SchedulingSettings()
  settings.offerTimeoutSeconds = 90
  let unbounded = settings
  settings.offerTimeoutSeconds = 301
  let tooLong = settings
  try await coordinator.application().test(.router) { client in
    let notTunable = try await client.put("/scheduling/tuning", try fleet.tuning(unbounded))
    #expect(notTunable.status == .badRequest)
    #expect(notTunable.problem == Problem(reason: "setting_not_tunable", detail: "offer_timeout_seconds"))
    let bounded = try fleet.successor(of: fleet.roster) { $0.scheduling = Fleet.schedulingBounds }
    coordinator.roster.replace(with: RosterHolder.Trust(roster: bounded, highestEpochSeen: 1))
    let outOfBounds = try await client.put("/scheduling/tuning", try fleet.tuning(tooLong))
    #expect(outOfBounds.status == .badRequest)
    #expect(outOfBounds.problem == Problem(reason: "tuning_out_of_bounds", detail: "offer_timeout_seconds"))
    let broken = try await client.put("/scheduling/tuning", try fleet.tuning(previous: Data(count: 32)))
    #expect(broken.status == .conflict)
    #expect(broken.problem?.reason == "tuning_chain_broken")
    let untouched = try await client.put("/scheduling/tuning", try fleet.tuning(touched: false))
    #expect(untouched.status == .forbidden)
    #expect(untouched.problem?.reason == "presence_required")
  }
}

enum CoordinatorTestError: Error {
  case notCreated, unexpected
}

// MARK: Mapping

@Test(.timeLimit(.minutes(1))) func everyRefusalHasADeliberateStatus() {
  for rejection in SignedObjectRejection.allCases {
    let status = APIProblem.queue(.object(rejection)).status
    #expect([400, 401, 403, 409, 500, 503].contains(status), "\(rejection)")
  }
  #expect(APIProblem.queue(.object(.replayed)).status == 409)
  #expect(APIProblem.queue(.object(.rosterStale)).status == 503)
  #expect(APIProblem.queue(.object(.expired)).status == 400)
  #expect(APIProblem.queue(.object(.wrongAudience)).status == 403)
  #expect(APIProblem.queue(.object(.unknownSigner)).status == 401)
  for denial in AuthorizationDenial.allCases {
    #expect(APIProblem.queue(.permissionDenied(denial)).status == 403)
    #expect(APIProblem.queue(.permissionDenied(denial)).reason == denial.rawValue)
  }
  // Which side of a capacity check failed shows in the reason.
  #expect(APIProblem.queue(.overCapacity).status == 409)
  #expect(APIProblem.queue(.overCapacity).reason == "over_capacity")
  #expect(APIProblem.queue(.rosterCapExceeded).status == 409)
  #expect(APIProblem.queue(.rosterCapExceeded).reason == "roster_cap_exceeded")
  #expect(APIProblem.queue(.settingNotTunable("queued_limit")).status == 400)
  #expect(APIProblem.queue(.tuningOutOfBounds("queued_limit")).status == 400)
  #expect(APIProblem.queue(.invalidTuning("lost")).status == 400)
  #expect(APIProblem.queue(.tuningChainBroken).status == 409)
  #expect(APIProblem.queue(.rosterChanged(checked: 1, current: 2)).status == 409)
  #expect(APIProblem.queue(.rosterChanged(checked: 1, current: 2)).reason == "roster_changed")
  let refusedWithRosters = APIProblem.refusedWithRosters(
    .rosterChanged(checked: 1, current: 2),
    RosterDelivery(rosters: [Data("roster".utf8)], rosterVersion: 2, checkpoint: nil), clockReset: nil)
  #expect(refusedWithRosters.status == 409)
  guard case .json(let body) = refusedWithRosters.response.body else {
    Issue.record("a problem without a JSON body")
    return
  }
  #expect(body.reason == "roster_changed")
  #expect(body.rosters?.map { Data($0.data) } == [Data("roster".utf8)])
  #expect(body.roster_version == 2)
  #expect(APIProblem.queue(.storeUnavailable).response.headers.Retry_hyphen_After == 5)
  #expect(APIProblem.queue(.quotaExceeded).response.headers.Retry_hyphen_After == nil)
}

/// A request refused because a roster was adopted between its check and its turn in the queue is logged with
/// the operation, its object type (`none` for the policy read, which has none) and both versions; other
/// refusals are not.
@Test(.timeLimit(.minutes(1))) func aRequestRefusedForARosterChangeIsLogged() async throws {
  let log = CapturedLog()
  let api = try Coordinator().api(logger: Logger(label: "test") { _ in log })
  let refusals: [(String, ObjectType?, APIProblem)] = [
    (Operations.startAttempt.id, .attemptStart, .queue(.rosterChanged(checked: 1, current: 2))),
    (
      Operations.reportHeartbeat.id, .heartbeat,
      .refusedWithRosters(
        .rosterChanged(checked: 2, current: 3),
        RosterDelivery(rosters: [], rosterVersion: 3, checkpoint: nil),
        clockReset: nil)
    ),
    (Operations.getSchedulingTuning.id, nil, .queue(.rosterChanged(checked: 3, current: 4))),
    (Operations.startAttempt.id, .attemptStart, .queue(.staleAttempt)),
  ]
  for (operation, objectType, refusal) in refusals {
    do {
      try await api.loggingRosterChange(of: operation, objectType: objectType) {
        () async throws(APIProblem) -> Void in
        throw refusal
      }
      Issue.record("\(refusal.reason) was not thrown on")
    } catch {
      #expect(error.reason == refusal.reason)
    }
  }
  #expect(log.all.map(\.1) == Array(repeating: "request_refused_roster_changed", count: 3))
  #expect(log.all.allSatisfy { $0.0 == .info })
  #expect(
    log.all.map(\.2) == [
      [
        "operation": "startAttempt", "object_type": "attempt-start", "checked_version": "1",
        "current_version": "2",
      ],
      [
        "operation": "reportHeartbeat", "object_type": "heartbeat", "checked_version": "2",
        "current_version": "3",
      ],
      [
        "operation": "getSchedulingTuning", "object_type": "none", "checked_version": "3",
        "current_version": "4",
      ],
    ])
}

@Test(.timeLimit(.minutes(1))) func theQueueAndTheSpecShareEveryEnumValue() throws {
  #expect(Set(JobState.allCases.map(\.rawValue)) == Set(Components.Schemas.JobState.allCases.map(\.rawValue)))
  #expect(
    Set(AttemptState.allCases.map(\.rawValue))
      == Set(Components.Schemas.AttemptState.allCases.map(\.rawValue)))
  #expect(Set(Band.allCases.map(\.rawValue)) == Set(Components.Schemas.Band.allCases.map(\.rawValue)))
  #expect(
    Set(RetrySafety.allCases.map(\.rawValue)) == Set(Components.Schemas.RetrySafety.allCases.map(\.rawValue)))
  #expect(
    Set(StopReason.allCases.map(\.rawValue)) == Set(Components.Schemas.StopReason.allCases.map(\.rawValue)))
  let statuses: [AttemptStatus] = [.started, .withdrawn, .stop(.superseded, cancelObject: nil)]
  #expect(
    Set(Components.Schemas.AttemptStatus.allCases)
      == Set(
        try statuses.map {
          try Components.Schemas.AttemptReply(AttemptReply(jobID: "", attempt: 1, status: $0)).status
        }))
}

// MARK: Live server

@Test(.timeLimit(.minutes(1))) func aLongPollOutlastsTheIdleTimeout() async throws {
  let coordinator = try Coordinator(sleeper: ContinuousClock())
  // Signed before the connection opens: the idle timeout runs from the heartbeat's answer, and signing between the
  // two can outlast it on a loaded runner, closing the connection before the claim is sent.
  let heartbeat = try coordinator.fleet.heartbeat()
  let claim = try coordinator.fleet.claim(waitSeconds: 6)
  var settings = ConnectionSettings()
  settings.idleSeconds = 3
  let app = try coordinator.application(.init(port: 0), connectionSettings: settings)
  try await app.test(.live) { client in
    _ = try await client.post("/nodes/heartbeat", heartbeat)
    let started = ContinuousClock.now
    let claimed = try await client.post("/attempts/claim", claim)
    #expect(claimed.status == .noContent)
    #expect(ContinuousClock.now - started >= .seconds(6))
    // An idle connection is still closed.
    try await Task.sleep(for: .milliseconds(4500))
    await #expect(throws: (any Error).self) { try await client.execute(uri: "/health", method: .get) }
  }
}

/// A claim waiting for work when the coordinator is stopped is answered with no work at once, so the coordinator
/// stops without waiting out the claim. The sleeper never moves, so nothing else could end the claim.
@Test(.timeLimit(.minutes(1))) func stoppingTheCoordinatorEndsWaitingClaimsAtOnce() async throws {
  let coordinator = try Coordinator()
  let claim = try coordinator.fleet.claim(waitSeconds: 20)
  // Its own client: the test's client is shut down before the coordinator is stopped.
  let waiting = try await coordinator.application(.init(port: 0)).test(.live) { client in
    _ = try await client.post("/nodes/heartbeat", try coordinator.fleet.heartbeat())
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let answer = Task {
      try await claimant.post(
        "/attempts/claim", headers: [.contentType: signedObjectMediaType], body: ByteBuffer(bytes: claim))
    }
    try await eventually { await coordinator.queue.waitingClaims == 1 }
    return (claimant, answer)
  }
  // The coordinator has stopped.
  #expect(try await waiting.1.value.head.status == .noContent)
  try await waiting.0.shutdown()
}

/// A claim's answer says the connection closes with it, since watching the connection for the claim reads it on past
/// the request: a client sends its next request on a new one. Other answers keep their connection.
@Test(.timeLimit(.minutes(1))) func aClaimsAnswerClosesItsConnection() async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application(.init(port: 0)).test(.live) { client in
    let heartbeat = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    #expect(heartbeat.status == .ok)
    #expect(heartbeat.headers[.connection] == nil)
    await coordinator.queue.completeClockExchange(of: Fleet.mac, agreeingWith: fleet.clock)
    _ = try await coordinator.queue.submit(try fleet.jobSpec())
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let claimed = try await claimant.post(
      "/attempts/claim", headers: [.contentType: signedObjectMediaType],
      body: ByteBuffer(bytes: try fleet.claim()))
    #expect(claimed.status == .ok)
    #expect(claimed.headers[.connection] == "close")
    try await claimant.shutdown()
  }
}

/// A claim whose connection has closed is withdrawn at once and is never given an offer, at any path the router takes
/// for the claim's. The sleeper never moves, so only the disconnect can end the wait.
@Test(
  .timeLimit(.minutes(1)),
  arguments: ["/attempts/claim", "/attempts/claim/", "//attempts/claim", "/attempts//claim"])
func aClaimWhoseConnectionClosedIsWithdrawnAndNeverOffered(path: String) async throws {
  let coordinator = try Coordinator()
  let fleet = coordinator.fleet
  try await coordinator.application(.init(port: 0)).test(.live) { client in
    _ = try await client.post("/nodes/heartbeat", try fleet.heartbeat())
    let claimant = TestClient(
      host: "localhost", port: try #require(client.port), configuration: .init(timeout: .seconds(50)))
    claimant.connect()
    let answer = Task {
      try await claimant.post(
        path, headers: [.contentType: signedObjectMediaType],
        body: ByteBuffer(bytes: try fleet.claim(waitSeconds: 20)))
    }
    try await eventually { await coordinator.queue.waitingClaims == 1 }

    try await claimant.shutdown()
    answer.cancel()
    try await eventually { await coordinator.queue.waitingClaims == 0 }

    guard case .created(let job) = try await coordinator.queue.submit(try fleet.jobSpec()) else {
      throw CoordinatorTestError.notCreated
    }
    #expect(try await coordinator.queue.job(job.jobID, for: Fleet.laptop).state == .queued)
  }
}

import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteQueue

/// SplitMix64: a small deterministic generator, so a failing seed replays the same operations and outcomes.
private struct SeededGenerator: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

/// Every (from, to) pair the state machine can produce, plus submission and fences (from == to).
private let allowedPairs: Set<String> = {
  var pairs: Set<String> = ["- queued"]
  let events: [QueueEvent] =
    [
      .offered, .specExpired, .cancel, .submitterNotActive, .started, .startedByHeartbeat, .refused,
      .nodeLost, .runtimeExceeded, .cancelWhileHeld, .stoppedAfterExpiry, .neverRanCancelled,
      .neverRanExpired, .lateRefusal, .lateRefusalCancelled, .lateRefusalExpired,
    ]
    + [.offerTimedOut, .nodeSuspect, .startNotPermitted, .overCapacity].map { QueueEvent.offerAbandoned($0) }
    + Outcome.allCases.map { QueueEvent.result($0) } + Outcome.allCases.map { QueueEvent.lateResult($0) }
  for state in JobState.allCases {
    pairs.insert("\(state.rawValue) \(state.rawValue)")
    for event in events {
      for safety in RetrySafety.allCases {
        for retry in [RetryDecision.allowed, .exhausted, .expiresFirst] {
          if let next = transition(from: state, on: event, retrySafety: safety, retry: retry) {
            pairs.insert("\(state.rawValue) \(next.to.rawValue)")
          }
        }
      }
    }
  }
  return pairs
}()

private let seeds: [UInt64] = [1, 2, 3]

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: seeds)
func randomOperationSequencesKeepTheQueueInvariants(seed: UInt64) async throws {
  _ = try await runRandomSequence(seed: seed)
}

/// Every run signs with fresh keys, salts and unique ids, so its job ids differ from the last run's; what the
/// queue does with a seed's operations must not.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: seeds)
func aSeedReplaysTheSameJobHistories(seed: UInt64) async throws {
  let first = try await runRandomSequence(seed: seed)
  let second = try await runRandomSequence(seed: seed)
  #expect(first.histories == second.histories)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theRandomSequencesReachTheInterestingPartsOfTheMachine() async throws {
  var reached: Set<String> = []
  for seed in seeds { reached.formUnion(try await runRandomSequence(seed: seed).reasons) }
  let wanted: Set<String> = [
    "offered", "started", "started_by_heartbeat", "refused_by_worker", "cancelled_by_submitter",
    "spec_expired", "node_suspect", "fenced_superseded", "runtime_exceeded",
    "started_without_acknowledgement",
  ]
  #expect(reached.isSuperset(of: wanted), "missed \(wanted.subtracting(reached).sorted())")
}

private struct RandomRun {
  /// The reasons reached, in job histories and node events.
  let reasons: Set<String>
  /// Each job's history, in submission order, without its job id.
  let histories: [[String]]
}

/// Runs one seeded sequence, checking the invariants after every step.
private func runRandomSequence(seed: UInt64) async throws -> RandomRun {
  var random = SeededGenerator(state: seed)
  var tuning = QueuePolicy.Tuning()
  tuning.runtimeGrace = 60
  let harness = try Harness(policy: try QueuePolicy(tuning))
  let fleet = harness.fleet
  let nodes = [Fleet.mac, Fleet.otherMac, Fleet.linux]
  let submitters = [Fleet.laptop, Fleet.agent, Fleet.otherAgent]
  var offers: [Offer] = []
  var jobIDs: [String] = []
  var terminal: [String: JobState] = [:]
  /// The reference model of recipients: whom each job was sealed to, as the submitter chose.
  var sealedTo: [String: Set<String>] = [:]

  for step in 0..<250 {
    do {
      switch Int.random(in: 0..<9, using: &random) {
      case 0, 1:
        // Placement breaks a tie in submission time by job id, which is random in every run (fresh salt and
        // unique id); a second per submission keeps the order the seed's.
        harness.clock.advance(by: 1)
        var schedule = Fleet.defaultSchedule
        schedule.resources.memoryBytes = Int64.random(in: 1...8, using: &random) << 30
        schedule.retrySafety = RetrySafety.allCases.randomElement(using: &random) ?? .idempotent
        schedule.nodeLabels = [[], ["macos"], ["linux"]].randomElement(using: &random)
        schedule.maxRuntimeSeconds = Int64.random(in: 30...600, using: &random)
        let chosen = nodes.filter { _ in Bool.random(using: &random) }
        let recipients = chosen.isEmpty ? nodes : chosen
        if case .created(let job) = try await harness.queue.submit(
          try fleet.jobSpec(
            by: submitters.randomElement(using: &random) ?? Fleet.laptop, schedule: schedule,
            sealedTo: recipients, lifetime: Int64.random(in: 120...3600, using: &random)))
        {
          jobIDs.append(job.jobID)
          sealedTo[job.jobID] = Set(recipients)
        }
      case 2:
        let sender = nodes.randomElement(using: &random) ?? Fleet.mac
        // Mostly its own attempts, as a node lists them; now and then another node's.
        var running: [AttemptReference] = []
        for offer in offers {
          let own = try node(of: offer, in: harness) == sender
          if Int.random(in: 0..<(own ? 2 : 8), using: &random) == 0 {
            running.append(AttemptReference(jobID: offer.jobID, attempt: offer.attempt))
          }
        }
        _ = try await harness.queue.heartbeat(try fleet.heartbeat(by: sender, running: running))
      case 3, 4:
        let node = nodes.randomElement(using: &random) ?? Fleet.mac
        if case .offer(let offer) = try await harness.queue.claim(try fleet.claim(by: node)) {
          offers.append(offer)
          #expect(sealedTo[offer.jobID]?.contains(node) == true, "seed \(seed) step \(step): not a recipient")
          #expect(
            try await harness.job(offer.jobID, for: try submitter(of: offer, in: harness)).state == .assigned)
        }
      case 5:
        if let offer = offers.randomElement(using: &random) {
          _ = try await harness.queue.start(
            try fleet.start(offer.jobID, attempt: offer.attempt, by: try node(of: offer, in: harness)),
            jobID: offer.jobID, attempt: offer.attempt)
        }
      case 6:
        if let offer = offers.randomElement(using: &random) {
          let outcome = Outcome.allCases.randomElement(using: &random) ?? .succeeded
          _ = try await harness.queue.report(
            try fleet.result(
              offer.jobID, attempt: offer.attempt, outcome: outcome, by: try node(of: offer, in: harness)),
            jobID: offer.jobID, attempt: offer.attempt)
        }
      case 7:
        if let jobID = jobIDs.randomElement(using: &random) {
          let submitter = try harness.database.withConnection { connection in
            try connection.row(
              "SELECT submitter FROM jobs WHERE job_id = ?1",
              [.blob(try #require(Data(lowercaseHex: jobID, count: 32)))]
            ) {
              try $0.text(0)
            }
          }
          _ = try await harness.queue.cancel(
            try fleet.cancel(jobID, by: submitter ?? Fleet.laptop), jobID: jobID)
        }
      default:
        try await harness.sweep(after: TimeInterval(Int.random(in: 0...90, using: &random)))
      }
    } catch let rejection as QueueRejection {
      #expect(rejection != .storeUnavailable, "seed \(seed) step \(step)")
    }
    try checkInvariants(harness, terminal: &terminal, context: "seed \(seed) step \(step)")
  }
  return try harness.database.withConnection { connection in
    RandomRun(
      reasons: Set(
        try connection.rows("SELECT reason FROM job_events UNION SELECT reason FROM node_events") {
          try $0.text(0)
        }),
      histories: try jobIDs.map { jobID in
        try connection.rows(
          """
          SELECT at || ' ' || coalesce(from_state, '-') || ' ' || to_state || ' ' || coalesce(attempt, '-') || ' '
            || coalesce(node_id, '-') || ' ' || reason
          FROM job_events WHERE job_id = ?1 ORDER BY sequence
          """, [.blob(try #require(Data(lowercaseHex: jobID, count: 32)))]
        ) { try $0.text(0) }
      })
  }
}

private func submitter(of offer: Offer, in harness: Harness) throws -> String {
  try harness.database.withConnection { connection in
    try connection.row(
      "SELECT submitter FROM jobs WHERE job_id = ?1",
      [.blob(try #require(Data(lowercaseHex: offer.jobID, count: 32)))]
    ) {
      try $0.text(0)
    } ?? ""
  }
}

private func node(of offer: Offer, in harness: Harness) throws -> String {
  try harness.database.withConnection { connection in
    try connection.row(
      "SELECT node_id FROM attempts WHERE job_id = ?1 AND number = ?2",
      [.blob(try #require(Data(lowercaseHex: offer.jobID, count: 32))), .integer(offer.attempt)]
    ) { try $0.text(0) } ?? ""
  }
}

private func checkInvariants(_ harness: Harness, terminal: inout [String: JobState], context: String) throws {
  let doubleLive = try harness.scalar(
    """
    SELECT count(*) FROM (SELECT job_id FROM attempts WHERE state IN ('offered', 'running')
    GROUP BY job_id HAVING count(*) > 1)
    """)
  #expect(doubleLive == 0, "\(context): a job with two live attempts")

  let overcommitted = try harness.scalar(
    """
    SELECT count(*) FROM nodes n WHERE n.memory_bytes < (SELECT coalesce(sum(j.memory_bytes), 0)
    FROM attempts a JOIN jobs j ON j.job_id = a.job_id WHERE a.node_id = n.node_id AND a.state IN ('offered', 'running'))
    """)
  #expect(overcommitted == 0, "\(context): a node holds more memory than it has")

  let offeredToOthers = try harness.scalar(
    """
    SELECT count(*) FROM attempts a
    WHERE NOT EXISTS (SELECT 1 FROM job_recipients r WHERE r.job_id = a.job_id AND r.node_id = a.node_id)
    """)
  #expect(offeredToOthers == 0, "\(context): an attempt on a node the job was not sealed to")

  let liveMismatch = try harness.scalar(
    """
    SELECT count(*) FROM jobs j WHERE (j.state IN ('assigned', 'running', 'cancel_requested'))
    != EXISTS (SELECT 1 FROM attempts a WHERE a.job_id = j.job_id AND a.state IN ('offered', 'running'))
    """)
  #expect(liveMismatch == 0, "\(context): a job's state disagrees with its live attempt")

  for agent in [Fleet.agent, Fleet.otherAgent] {
    let live = try harness.scalar(
      """
      SELECT count(*) FROM attempts a JOIN jobs j ON j.job_id = a.job_id
      WHERE j.submitter = ?1 AND a.state IN ('offered', 'running')
      """, [.text(agent)])
    #expect(live <= 2, "\(context): \(agent) has \(live) live attempts")
    #expect(
      try harness.scalar(
        "SELECT count(*) FROM jobs WHERE submitter = ?1 AND state = 'queued'", [.text(agent)]) <= 20)
  }

  let (states, pairs) = try harness.database.withConnection { connection in
    (
      try connection.rows("SELECT lower(hex(job_id)), state FROM jobs") { (try $0.text(0), try $0.text(1)) },
      try connection.rows("SELECT coalesce(from_state, '-') || ' ' || to_state FROM job_events") {
        try $0.text(0)
      }
    )
  }
  for (id, raw) in states {
    let state = try #require(JobState(rawValue: raw))
    if let final = terminal[id] { #expect(state == final, "\(context): terminal job \(id) changed") }
    if state.isTerminal { terminal[id] = state }
  }
  for pair in pairs {
    #expect(allowedPairs.contains(pair), "\(context): transition \(pair) is not in the table")
  }

  // Fencing (docs/spec/job-queue.md): the latest attempt of an outcome-unknown job is never fenced, and each
  // fence is logged once.
  #expect(
    try harness.scalar(
      """
      SELECT count(*) FROM job_events e JOIN jobs j ON j.job_id = e.job_id
      WHERE j.state = 'outcome_unknown' AND e.reason LIKE 'fenced_%'
        AND e.attempt = (SELECT max(number) FROM attempts a WHERE a.job_id = e.job_id)
      """) == 0,
    "\(context): an outcome-unknown job's attempt was fenced")
  #expect(
    try harness.scalar(
      """
      SELECT count(*) FROM (SELECT 1 FROM job_events WHERE reason LIKE 'fenced_%'
      GROUP BY job_id, attempt, reason HAVING count(*) > 1)
      """) == 0, "\(context): a fence logged twice")
}

import CerebryteCore
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation
import Synchronization

/// The coordinator's job queue (docs/spec/job-queue.md).
///
/// Signed requests are checked outside the actor, where signature verification costs nothing to other
/// requests. Inside it, each decision runs without suspending: that the roster is still the one the request
/// was checked against, admission checks, then one database transaction that records the object against
/// replay and makes the change. A request whose change fails is not spent; the client may send it again.
public actor JobQueue {
  /// The policy in force: the defaults under the roster's scheduling bounds and the current tuning.
  public nonisolated var policy: QueuePolicy { inForce.withLock { $0 } }
  private let defaults: QueuePolicy
  private let inForce: Mutex<QueuePolicy>
  /// Content hash of the roster ``policy`` was last computed under; nil until the first request or sweep.
  private var policyRoster: Data?
  private let database: Database
  let gate: RequestGate
  /// The roster chain and checkpoint, kept in the coordinator database.
  let rosters: RosterStore
  /// The newest checkpoint naming the current roster, delivered with every heartbeat reply.
  var checkpoint: VerifiedCheckpoint?
  /// The newest relay admission record of the current roster, kept in the coordinator database
  /// (docs/spec/relay.md, "Admission"); changed only in the turn that writes it.
  var relayAdmission: HeldRelayAdmission? {
    didSet {
      heldRelayAdmissionCopy.withLock { $0 = relayAdmission }
      if relayAdmission != nil { relayAdmissionAwaitedSince = nil }
    }
  }
  /// `relayAdmission`, read off the queue: set in every turn that changes it, as it changes, so a publication
  /// answers an exact repeat, and checks any other record, without waiting for the queue.
  nonisolated let heldRelayAdmissionCopy = Mutex<HeldRelayAdmission?>(nil)
  /// When the coordinator adopted the first roster naming a relay since a record was last held, by its clock: nil
  /// since a record was held, while the roster names no relay, and for a roster loaded at start.
  /// `relay_admission_stale` waits the clock tolerance after it, for the record the vault signs with the roster, so
  /// further adoptions without a record never put the alert off.
  var relayAdmissionAwaitedSince: Int64?
  /// Whether `relay_admission_stale` stands raised: from its crossing until an unexpired record is held, or the
  /// roster names no relay.
  var relayAdmissionStaleRaised = false
  /// Checks relay admission records against the current roster, and records them against replay: only the verifier
  /// that checked one can commit it.
  let relayAdmissions: RelayAdmissionVerifier
  /// The staleness bounds the roster is past, each raised once when crossed.
  private var staleBoundsRaised: Set<Int64> = []
  private let clock: any VerifyingClock
  private let sleeper: any Clock<Duration>
  let alerts: @Sendable (QueueAlert) -> Void
  let notices: @Sendable (QueueNotice) -> Void
  private let storeErrors: StoreErrorReporter
  /// How long an alive node that may run jobs goes without a valid prekey before `node_without_prekey` is raised.
  public nonisolated let nodeWithoutPrekeyAfter: Int64
  /// How many of a job's offers a node may refuse because its clock refuses new work before it is excluded from the
  /// job.
  public nonisolated let clockRefusalsExclusionThreshold: Int64
  /// Alive nodes that may run jobs and hold no valid prekey: since when, for `node_without_prekey`.
  var prekeyMissing: [String: PrekeyAbsence] = [:]
  /// Queued jobs none of whose recipients could be offered them, as of the last check: `queue_jobs_without_recipient`.
  var jobsWithoutRecipient: Set<Data> = []
  /// Jobs `job_without_recipient` was raised for, each once, kept until the job ends.
  var jobsWithoutRecipientRaised: Set<Data> = []
  /// The process's metrics, injected at composition (docs/spec/metrics.md).
  public nonisolated let metrics: MetricRegistry
  /// What the transaction in progress has changed, counted once it commits and dropped if it rolls back.
  var uncommitted: [Counted] = []
  /// Whether a transaction is open, so that what is decided inside it waits to be counted.
  var writing = false
  /// `enrollment_without_token` and each reason `enrollment_request_refused` is logged with, let through once per
  /// window.
  let enrollmentReports: Mutex<EventWindow>
  /// The sealing checks whose failure was raised, until each next succeeds.
  var failingSealingChecks: Set<SealingCheck> = []
  /// Each node's newest metrics report, in memory only: a restart loses them, and the next reports refill them.
  /// Changed only by the actor; read outside it by the scrape listener.
  let nodeMetrics = Mutex(NodeMetricsReports())
  /// How long after the coordinator took a node's report it is stale.
  public nonisolated let nodeMetricsStaleAfter: Int64
  /// Whether the text output carries the series of the nodes' reports.
  public nonisolated let exportsNodeReports: Bool
  /// Each node's clock offset, measured from its heartbeat exchanges, and its standing, in memory only.
  public nonisolated let clockOffsets: NodeClockOffsets
  /// The limits each node's clock offset is judged by, each within its range.
  public nonisolated let clockOffsetLimits: ClockOffsetLimitSettings
  /// Whether `clock_offset_refused_share` stands raised: from its crossing until the share falls below it.
  private var refusedShareRaised = false
  /// Seconds an alive node is heard `unmeasured` before it is logged and `clock_unmeasured_nodes` counts it.
  public nonisolated let clockUnmeasuredAfter: Int64
  /// Whether `clock_unmeasured_nodes` stands raised: while any node is counted.
  private var unmeasuredRaised = false
  /// Since when the clock had taken work as of the last check for unmeasured nodes.
  private var unmeasuredTimedSince: Int64?
  /// Each node credited since its last heartbeat taken, in memory only, for `node_liveness_credited`.
  private var credited: [String: CreditedLiveness] = [:]
  /// Refused publications already raised, by content hash: each is raised once, however often it is sent.
  private let raisedRefusals = Mutex(RecentContentHashes(capacity: 4096))
  /// Node silence is measured from no earlier than this, so a coordinator outage does not make every node
  /// lost at restart. Brought back by a quarantine when the start read a clock that ran ahead.
  var startedAt: Int64
  /// How long the coordinator's clock has refused new work (docs/spec/time.md, "In the coordinator and the worker").
  private let clockRefusals: @Sendable () -> ClockRefusals
  /// The coordinator's latest clock reset, if one was applied (docs/spec/time.md, "Claims and heartbeats signed
  /// before a reset").
  nonisolated let latestClockReset: @Sendable () -> LatestReset?
  /// Time on the monotonic clock since the queue's clock guard was made, which measures how long ago the reports
  /// held were taken.
  private nonisolated let elapsed: @Sendable () -> Duration
  /// The refused seconds every live attempt's deadlines have been pushed out by.
  private var refusedSecondsMadeUp: Int64 = 0
  private var waiters: [UUID: Waiter] = [:]
  private var arrivals: UInt64 = 0

  /// A claim waiting for work: woken when work may fit, expired when its wait ends or a newer claim from its
  /// node replaces it.
  private struct Waiter {
    let node: String
    let arrival: UInt64
    var expired = false
    var continuation: CheckedContinuation<Void, Never>?
  }

  /// - Parameters:
  ///   - database: the coordinator database (``CoordinatorDatabase``); it also holds the replay store.
  ///   - clock: wall time for timestamps and signed-object checks.
  ///   - sleeper: times claim waits.
  ///   - policy: the defaults, which the roster's bounds and the tuning adjust.
  ///   - notices: what the queue did on its own that the operator's log shows, such as a prekey dropped.
  ///   - metrics: where the queue counts.
  ///   - enrollmentLogWindow: seconds between two `enrollment_without_token` alerts, and between two
  ///     `enrollment_request_refused` lines for one reason; what falls between is counted.
  ///   - nodeWithoutPrekeyAfter: seconds an alive node that may run jobs goes without a valid prekey before
  ///     `node_without_prekey` is raised.
  ///   - clockRefusals: how long the clock guard behind `clock` has refused new work. The sweep changes nothing
  ///     while it refuses, and once it takes work again node silence is measured from then and every live
  ///     attempt's deadlines are pushed out by the time refused.
  ///   - clockRefusalsExclusionThreshold: offers of one job a node may refuse with `clock_refused` before it is
  ///     excluded from the job and `clock_refusals_repeated` is raised.
  ///   - nodeMetricsStaleAfter: seconds after the coordinator took a node's metrics report that it is stale.
  ///   - exportsNodeReports: whether the text output carries the series of the nodes' reports.
  ///   - clockOffsetWindow: the heartbeat exchanges each node's clock offset estimate is the narrowest of; one
  ///     outside ``clockOffsetWindowRange`` is taken as its nearer end.
  ///   - clockOffsetRestartFloor, clockOffsetRestartDriftPPM: how far, in milliseconds plus parts per million of the
  ///     time since the estimate's sample, an exchange's bounds may be from the estimate's before it starts again;
  ///     each one outside its range is taken as its nearer end.
  ///   - clockOffsetLimits: the limits each node's clock offset is judged by; each one outside its range is taken as
  ///     its nearer end.
  ///   - clockUnmeasuredAfter: seconds an alive node is heard `unmeasured` before `node_clock_unmeasured` is
  ///     noticed for it and `clock_unmeasured_nodes` is raised.
  ///   - elapsed: time on the monotonic clock of the guard behind `clock`, which measures how long ago a report was
  ///     taken; with none, `clock` measures it, for a queue whose clock is not guarded.
  ///   - latestClockReset: the latest reset of the guard behind `clock`, nil before any. A heartbeat below its node's
  ///     floor is taken only for a reset of its node signed since this one was applied, and one signed before is not
  ///     held while its node's floor is ahead.
  public init(
    database: Database, roster: RosterHolder, clock: any VerifyingClock, sleeper: any Clock<Duration>,
    metrics: MetricRegistry, policy: QueuePolicy = QueuePolicy(),
    alerts: @escaping @Sendable (QueueAlert) -> Void = { _ in },
    notices: @escaping @Sendable (QueueNotice) -> Void = { _ in },
    enrollmentLogWindow: Int64 = JobQueue.defaultEnrollmentLogWindow,
    nodeWithoutPrekeyAfter: Int64 = JobQueue.defaultNodeWithoutPrekeyAfter,
    clockRefusals: @escaping @Sendable () -> ClockRefusals = { .neverRefused },
    clockRefusalsExclusionThreshold: Int64 = JobQueue.defaultClockRefusalsExclusionThreshold,
    nodeMetricsStaleAfter: Int64 = JobQueue.defaultNodeMetricsStaleAfter, exportsNodeReports: Bool = true,
    clockOffsetWindow: Int64 = JobQueue.defaultClockOffsetWindow,
    clockOffsetRestartFloor: Int64 = JobQueue.defaultClockOffsetRestartFloor,
    clockOffsetRestartDriftPPM: Int64 = JobQueue.defaultClockOffsetRestartDriftPPM,
    clockOffsetLimits: ClockOffsetLimitSettings = .defaults,
    clockUnmeasuredAfter: Int64 = JobQueue.defaultClockUnmeasuredAfter,
    elapsed: (@Sendable () -> Duration)? = nil,
    latestClockReset: @escaping @Sendable () -> LatestReset? = { nil }
  ) {
    self.database = database
    let replayStore = SQLiteReplayStore(database: database)
    self.gate = RequestGate(roster: roster, clock: clock, replayStore: replayStore)
    self.relayAdmissions = RelayAdmissionVerifier(
      fleetID: roster.fleet.fleetID, trust: roster.fleet.rosters, clock: clock, replayStore: replayStore)
    let storeErrors = StoreErrorReporter(
      metrics: metrics, notices: notices, now: { wholeSeconds(clock.now()) })
    self.storeErrors = storeErrors
    self.rosters = RosterStore(
      database: database, trust: roster.fleet, clock: clock, storeFailed: { storeErrors.report($0) })
    self.clock = clock
    self.sleeper = sleeper
    self.alerts = alerts
    self.notices = notices
    self.metrics = metrics
    self.defaults = policy
    self.inForce = Mutex(policy)
    self.enrollmentReports = Mutex(EventWindow(seconds: enrollmentLogWindow))
    self.nodeWithoutPrekeyAfter = nodeWithoutPrekeyAfter
    self.nodeMetricsStaleAfter = nodeMetricsStaleAfter
    self.exportsNodeReports = exportsNodeReports
    self.clockOffsets = NodeClockOffsets(
      window: clockOffsetWindow,
      tolerance: ClockOffsetTolerance(
        floorMilliseconds: clockOffsetRestartFloor, driftPartsPerMillion: clockOffsetRestartDriftPPM),
      metrics: metrics)
    self.clockOffsetLimits = clockOffsetLimits.clamped
    metrics.set(MetricCatalog.nodeClockRefusedShareFiring, to: 0)
    self.clockUnmeasuredAfter = clockUnmeasuredAfter
    metrics.set(MetricCatalog.nodeClockUnmeasuredNodes, to: 0)
    metrics.set(MetricCatalog.nodeClockUnmeasuredFiring, to: 0)
    metrics.set(MetricCatalog.nodeLivenessCreditedNodes, to: 0)
    self.startedAt = wholeSeconds(clock.now())
    self.clockRefusals = clockRefusals
    self.unmeasuredTimedSince = clockRefusals().takingWorkSince
    self.clockRefusalsExclusionThreshold = clockRefusalsExclusionThreshold
    self.elapsed = elapsed ?? { .seconds(clock.now().timeIntervalSince1970) }
    self.latestClockReset = latestClockReset
  }

  /// An honest worker refuses an offer of one job for its clock at most once each time its clock refuses work, so
  /// it reaches the default only across three separate refusals of its clock, which rarely happens. Lapsed offers
  /// are counted apart.
  public static let defaultClockRefusalsExclusionThreshold: Int64 = 3
  public static let clockRefusalsExclusionThresholdRange: ClosedRange<Int64> = 2...10

  /// Eight exchanges, two minutes of heartbeats, as NTP's clock filter keeps eight.
  public static let defaultClockOffsetWindow = ClockOffsetEstimator.defaultWindow
  public static let clockOffsetWindowRange = ClockOffsetEstimator.windowRange
  public static let defaultClockOffsetRestartFloor = ClockOffsetTolerance.defaultFloorMilliseconds
  public static let clockOffsetRestartFloorRange = ClockOffsetTolerance.floorRange
  public static let defaultClockOffsetRestartDriftPPM = ClockOffsetTolerance.defaultDriftPartsPerMillion
  public static let clockOffsetRestartDriftRange = ClockOffsetTolerance.driftRange

  /// Four heartbeat intervals: a healthy node is measured by its second heartbeat, so this rides out a few
  /// lost exchanges, and matches the default time of silence before a node is suspect.
  public static let defaultClockUnmeasuredAfter: Int64 = 4 * JobObjects.heartbeatInterval
  /// From two heartbeat intervals, so one lost exchange is not reported, to an hour.
  public static let clockUnmeasuredAfterRange: ClosedRange<Int64> = (2 * JobObjects.heartbeatInterval)...3_600

  nonisolated var now: Int64 { wholeSeconds(clock.now()) }

  /// Whole seconds of ``elapsed``.
  nonisolated var elapsedSeconds: Int64 { elapsed().components.seconds }

  // MARK: Submit

  /// Queues a signed `job-spec`, or returns the job it already queued.
  public nonisolated func submit(_ encoded: Data) async throws(QueueRejection) -> SubmitOutcome {
    let request = try gate.check(
      encoded, as: .jobSpec, from: JobObjects.submitterKinds, body: JobSpecBody.self)
    let schedule: ValidSchedule
    do {
      schedule = try request.body.validated()
    } catch {
      throw QueueRejection(error)
    }
    // The coordinator reads the box's header only, for its recipients; it holds no key that opens it.
    let box: SealedBox
    do {
      box = try request.body.sealedPayload()
    } catch {
      throw .sealedPayload(error)
    }
    // Agents may only lower their priority below the class default (docs/scheduling.md).
    if request.signer.kind == .agent, ![.batch, .background].contains(schedule.band) {
      throw .bandNotAllowed
    }
    return try await submit(request, schedule: schedule, recipients: box.recipients.map(JobRecipient.init))
  }

  func submit(
    _ request: CheckedRequest<JobSpecBody>, schedule: ValidSchedule, recipients: [JobRecipient]
  ) throws(QueueRejection) -> SubmitOutcome {
    try requireCheckedUnderCurrentRoster(request)
    try refreshPolicy()
    let submitter = request.signer.id
    let header = request.object.header
    if request.isRepeat { return try existingJob(request) }
    if request.signer.kind != .operatorDevice {
      let queued = try read { try $0.queuedJobCount(submitter: submitter) }
      if queued >= policy.queuedLimit {
        // An object already queued is answered with its job even at the limit, replay record or not.
        if try read({ try $0.job(submitter: submitter, uniqueID: header.uniqueID.bytes) }) != nil {
          return try existingJob(request)
        }
        throw .quotaExceeded
      }
    }
    let now = self.now
    let outcome = try accept(request) { connection, verified -> SubmitOutcome in
      // Reached only when the first object's replay record is gone (lapsed, or lost to a restore).
      if let existing = try connection.job(submitter: submitter, uniqueID: header.uniqueID.bytes) {
        guard existing.id == request.contentHash else { throw QueueRejection.conflictingResubmission }
        return .existing(try record(existing, in: connection))
      }
      let job = JobRow(
        id: request.contentHash, submitter: submitter, uniqueID: header.uniqueID.bytes, spec: request.encoded,
        schedule: schedule, issuedAt: header.issuedAt, expiresAt: header.expiresAt, submittedAt: now,
        notBefore: now, state: .queued,
        stateReason: verified.acceptedUnderDevelopmentKey ? .submittedUnderDevelopmentKey : .submitted,
        infrastructureRetries: 0, cancelObject: nil, rosterVersion: request.trust.roster.rosterVersion)
      try connection.insertJob(job)
      try connection.insertRecipients(recipients, of: job.id)
      try connection.appendEvent(
        job: job.id, at: now, from: nil, to: .queued, attempt: nil, node: nil, reason: job.stateReason)
      uncommitted.append(.transition(to: .queued, reason: job.stateReason))
      return .created(try record(job, in: connection))
    }
    guard let outcome else { return try existingJob(request) }
    // Committed: a failure of the check is noticed, never answered as the submit's.
    if case .created = outcome {
      let roster = request.trust.roster
      checkSealing(.jobsWithoutRecipient) { () throws(QueueRejection) in
        try raiseJobsWithoutRecipient(under: roster, at: now)
      }
    }
    wakeWaiters()
    return outcome
  }

  /// A repeat of a submitted object: the same content is the same job; other content under the same signer
  /// and unique id is a conflict.
  private func existingJob(_ request: CheckedRequest<JobSpecBody>) throws(QueueRejection) -> SubmitOutcome {
    try read { connection in
      guard
        let job = try connection.job(
          submitter: request.signer.id, uniqueID: request.object.header.uniqueID.bytes)
      else { throw QueueRejection.object(.replayed) }
      guard job.id == request.contentHash else { throw QueueRejection.conflictingResubmission }
      return .existing(try record(job, in: connection))
    }
  }

  // MARK: Cancel

  /// Cancels the submitter's own job: at once when not started, through its worker when running.
  public nonisolated func cancel(_ encoded: Data, jobID: String) async throws(QueueRejection) -> JobRecord {
    let request = try gate.check(
      encoded, as: .jobCancel, from: JobObjects.submitterKinds, body: CancelBody.self)
    guard request.body.jobID == jobID else { throw .pathBodyMismatch }
    return try await cancel(request)
  }

  func cancel(_ request: CheckedRequest<CancelBody>) throws(QueueRejection) -> JobRecord {
    try requireCheckedUnderCurrentRoster(request)
    try refreshPolicy()
    try makeUpForRefusals()
    let job = try ownJob(request.body.jobID, submitter: request.signer.id)
    try authorize(
      .jobsCancel, request, attributes: RequestAttributes(jobClass: job.schedule.jobClass, own: true))
    if request.isRepeat { return try repeatedCancel(request, of: job) }
    // A job stopped for its spec's expiry holds no cancel yet; this one is kept, and wins. A held cancel gives
    // way only to a newer one, so one that expired before its node heard of it cannot block a later one.
    if job.state == .canceled
      || (job.state == .cancelRequested && !Self.isNewer(request.object, than: job.cancelObject))
    {
      return try read { try record(job, in: $0) }
    }
    guard !job.state.isTerminal, job.state != .outcomeUnknown else { throw .alreadyTerminal }
    let now = self.now
    let canceled = try accept(request) { connection, _ in
      var job = job
      // Only a `cancel_requested` job holds a cancel by now: its node is relayed the newer one instead.
      let replacing = job.cancelObject != nil
      job.cancelObject = request.encoded
      var attemptNumber: Int64?
      var node: String?
      var event = QueueEvent.cancel
      if var live = try connection.liveAttempt(of: job.id) {
        attemptNumber = live.number
        node = live.nodeID
        if replacing {
          // Still waiting for its node, now with the newer cancel.
        } else if try job.state == .cancelRequested || isHeld(live, of: job, at: now, in: connection) {
          // Its node may have it in hand: the cancel waits for the node.
          event = .cancelWhileHeld
        } else if live.state == .offered {
          try end(&live, as: .canceled, reason: .canceledBySubmitter, at: now, in: connection)
        }
      }
      try applyExpected(event, to: &job, attempt: attemptNumber, node: node, at: now, in: connection)
      return try record(job, in: connection)
    }
    guard let canceled else { return try repeatedCancel(request, of: job) }
    // A canceled offer frees its node's capacity and its submitter's live-attempt slot.
    wakeWaiters()
    return canceled
  }

  /// Whether `cancel` was issued later than `held`; any cancel is newer than none.
  private static func isNewer(_ cancel: SignedObject, than held: Data?) -> Bool {
    guard let held else { return true }
    guard let heldIssuedAt = try? SignedObject(parsing: held).header.issuedAt else { return true }
    return cancel.header.issuedAt > heldIssuedAt
  }

  private func repeatedCancel(
    _ request: CheckedRequest<CancelBody>, of job: JobRow
  ) throws(QueueRejection) -> JobRecord {
    let sameObject =
      job.cancelObject.flatMap { try? SignedObject(parsing: $0).contentHash } == request.contentHash
    guard sameObject || job.state == .canceled || job.state == .cancelRequested else {
      throw .object(.replayed)
    }
    return try read { try record(job, in: $0) }
  }

  // MARK: Claim

  /// Offers the claiming node the next job that fits it, waiting up to the claim's `wait_seconds` for one.
  public nonisolated func claim(_ encoded: Data) async throws(QueueRejection) -> ClaimOutcome {
    let request = try gate.check(encoded, as: .jobClaim, from: [.node], body: ClaimBody.self)
    return try await claim(request)
  }

  func claim(_ request: CheckedRequest<ClaimBody>) async throws(QueueRejection) -> ClaimOutcome {
    // Only before the claim is recorded: once it waits, each placement pass judges the node under the roster
    // held then.
    try requireCheckedUnderCurrentRoster(request)
    // Against the limit in force under the roster now, which a tuning or a new roster may just have lowered.
    try refreshPolicy()
    try makeUpForRefusals()
    guard (0...policy.maximumClaimWait).contains(request.body.waitSeconds) else {
      throw .invalidBody("wait_seconds must be 0 to \(policy.maximumClaimWait)")
    }
    // Which jobs the node may run is decided per job, at placement.
    try authorize(.nodeJobsRun, request, attributes: nil)
    let node = request.signer.id
    let claimID = request.object.header.uniqueID.bytes
    if request.isRepeat { return try repeatedClaim(node: node, claimID: claimID) }
    try requireAboveItsNodesFloor(request, reporting: nil)
    guard try read({ try $0.node(node) })?.liveness == .alive else { throw .heartbeatRequired }
    try requireClockNotRefused(node)
    let accepted = try accept(request) { connection, _ in
      try RequestFloorStore.raise(node, to: request.object.header.issuedAt, in: connection)
      return true
    }
    guard accepted != nil else {
      return try repeatedClaim(node: node, claimID: claimID)
    }
    let wait = request.body.waitSeconds
    if wait == 0 { return try offer(to: node, claimID: claimID).map { .offer($0) } ?? .noWork }

    let waiter = UUID()
    arrivals += 1
    waiters[waiter] = Waiter(node: node, arrival: arrivals)
    replaceOlderClaims(of: node)
    let timer = Task { [sleeper] in
      guard (try? await sleeper.sleep(for: .seconds(wait))) != nil else { return }
      self.expire(waiter)
    }
    defer {
      timer.cancel()
      waiters[waiter] = nil
    }
    while !Task.isCancelled {
      if let offer = try offer(to: node, claimID: claimID) { return .offer(offer) }
      guard waiters[waiter]?.expired == false else { break }
      await suspend(waiter)
    }
    return .noWork
  }

  /// Keeps the node's newest waiting claims, up to its limit; older ones end with no work.
  private func replaceOlderClaims(of node: String) {
    let waiting = waiters.filter { $0.value.node == node && !$0.value.expired }
      .sorted { $0.value.arrival > $1.value.arrival }
    for (id, _) in waiting.dropFirst(Int(policy.waitingClaimsPerNode)) { expire(id) }
  }

  /// A repeated claim gets the offer it already produced, while that offer stands.
  private func repeatedClaim(node: String, claimID: Data) throws(QueueRejection) -> ClaimOutcome {
    try read { connection in
      guard let attempt = try connection.attempt(node: node, claimUniqueID: claimID),
        attempt.state == .offered,
        let job = try connection.job(attempt.jobID)
      else { throw QueueRejection.object(.replayed) }
      return .offer(
        Offer(
          jobID: job.id.lowercaseHex, attempt: attempt.number, jobSpec: job.spec,
          offerExpiresAt: attempt.offerExpiresAt))
    }
  }

  /// Placement against the roster current now, never the one a waiting claim arrived under: only jobs the
  /// roster lets the node run, within its capacity as capped by the roster.
  private func offer(to node: String, claimID: Data) throws(QueueRejection) -> Offer? {
    let now = self.now
    // Only to a node heard since the coordinator started, and measured within the refuse limit.
    guard !clockOffsets.withholdsWork(from: node), let roster = gate.roster.current?.roster,
      let eligibility = NodeEligibility(node, under: roster, at: now)
    else { return nil }
    return try write { connection in
      guard let nodeRow = try connection.node(node), nodeRow.liveness == .alive,
        try connection.unstartedOffers(on: node) < policy.unstartedOffersPerNode
      else { return nil }
      var candidates: [JobRow] = []
      for var job in try connection.dispatchableJobs(at: now) where job.expiresAt >= now {
        if Self.isActive(job.submitter, in: roster, at: now) {
          if eligibility.allows(job) { candidates.append(job) }
        } else if roster.rosterVersion >= job.rosterVersion {
          // Suspension drops the submitter's queued jobs (docs/permissions.md); a roster older than the one
          // the job was accepted under never does.
          try applyExpected(.submitterNotActive, to: &job, attempt: nil, node: nil, at: now, in: connection)
        }
      }
      let inUse = try connection.resourcesInUse(on: node)
      // What it reports, never more than its roster caps. A cap lowered below what is in use leaves nothing free.
      let capacity = nodeRow.capacity.limited(to: eligibility.ceiling)
      let placementNode = PlacementNode(
        labels: eligibility.labels,
        free: Resources(
          memoryBytes: capacity.memoryBytes - inUse.memoryBytes,
          cpuMillis: capacity.cpuMillis - inUse.cpuMillis,
          gpus: capacity.gpus - inUse.gpus, macosVMSlots: capacity.macosVMSlots - inUse.macosVMSlots),
        excluded: try connection.jobsExcluded(
          for: node, abandonedThreshold: policy.abandonedOffersBeforeExclusion,
          clockRefusedThreshold: clockRefusalsExclusionThreshold),
        sealedTo: try connection.jobsSealed(to: node))
      let identities = Dictionary(
        roster.document.identities.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
      let limits = PlacementLimits(
        liveAttempts: try connection.liveAttemptCounts(),
        limited: Set(candidates.map(\.submitter).filter { identities[$0] != .operatorDevice }),
        liveAttemptLimit: Int(policy.liveAttemptLimit))
      guard var job = place(candidates, on: placementNode, limits: limits) else { return nil }
      let attempt = AttemptRow(
        jobID: job.id, number: try connection.nextAttemptNumber(of: job.id), nodeID: node,
        claimUniqueID: claimID, state: .offered, offeredAt: now, offerExpiresAt: now + policy.offerTimeout,
        startedAt: nil, endedAt: nil, endReason: nil, resultObject: nil)
      try connection.insertAttempt(attempt)
      try applyExpected(.offered, to: &job, attempt: attempt.number, node: node, at: now, in: connection)
      return Offer(
        jobID: job.id.lowercaseHex, attempt: attempt.number, jobSpec: job.spec,
        offerExpiresAt: attempt.offerExpiresAt)
    }
  }

  /// Why the node's live attempts, an offer about to start among them, do not fit its last reported capacity
  /// as capped by `roster`, or nil when they fit. ``TransitionReason/overCapacity`` when they exceed the node's
  /// own report, which counts against the node; ``TransitionReason/startNotPermitted`` when only the roster's
  /// caps refuse them, or the node has no caps or no report.
  private static func capacityShortfall(
    of node: String, under roster: VerifiedRoster, in connection: Connection
  ) throws -> TransitionReason? {
    guard let caps = roster.document.identities.first(where: { $0.id == node })?.capacityCaps,
      let ceiling = Capacity.ceiling(of: caps), let reported = try connection.node(node)?.capacity
    else { return .startNotPermitted }
    let inUse = try connection.resourcesInUse(on: node)
    guard inUse.fit(in: reported.resources) else { return .overCapacity }
    guard inUse.fit(in: reported.limited(to: ceiling).resources) else { return .startNotPermitted }
    return nil
  }

  static func isActive(_ id: String, in roster: VerifiedRoster, at now: Int64) -> Bool {
    guard let entry = roster.entry(for: .rosterKey(id)), entry.isActive else { return false }
    return entry.expiresAt.map { now <= $0 } ?? true
  }

  private func suspend(_ id: UUID) async {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled || waiters[id]?.expired != false {
          continuation.resume()
        } else {
          waiters[id]?.continuation = continuation
        }
      }
    } onCancel: {
      Task { await self.expire(id) }
    }
  }

  private func expire(_ id: UUID) {
    waiters[id]?.expired = true
    resume(id)
  }

  private func resume(_ id: UUID) {
    let continuation = waiters[id]?.continuation
    waiters[id]?.continuation = nil
    continuation?.resume()
  }

  /// Claims currently waiting for work.
  var waitingClaims: Int { waiters.values.filter { $0.continuation != nil }.count }

  /// Wakes every waiting claim to look again: work was queued or capacity freed.
  private func wakeWaiters() {
    for id in waiters.keys { resume(id) }
  }

  // MARK: Start

  /// Acknowledges an offer: the node starts the job only after this succeeds.
  public nonisolated func start(
    _ encoded: Data, jobID: String, attempt: Int64
  ) async throws(QueueRejection) -> JobRecord {
    let request = try gate.check(encoded, as: .attemptStart, from: [.node], body: AttemptReference.self)
    guard request.body == AttemptReference(jobID: jobID, attempt: attempt) else { throw .pathBodyMismatch }
    return try await start(request)
  }

  func start(_ request: CheckedRequest<AttemptReference>) throws(QueueRejection) -> JobRecord {
    try requireCheckedUnderCurrentRoster(request)
    try refreshPolicy()
    try makeUpForRefusals()
    // Before the attempt is looked up, so a node that may run nothing learns nothing about attempts.
    try authorize(.nodeJobsRun, request, attributes: nil)
    let (job, attempt) = try nodeAttempt(request.body, node: request.signer.id)
    // Only a start its node was told of is acknowledged again: a held offer told to stop never was.
    if attempt.state == .running, try read({ try $0.wasToldStarted(job: job.id, attempt: attempt.number) }) {
      return try read { try record(job, in: $0) }
    }
    guard !request.isRepeat else { throw .object(.replayed) }
    let now = self.now
    if job.state == .cancelRequested, [.offered, .running].contains(attempt.state) {
      // A held offer with a cancel or the spec's expiry pending, perhaps already told to stop: asking to start
      // shows the node never ran it.
      try write { connection in
        var job = job
        var attempt = attempt
        let canceled = job.cancelObject != nil
        try end(
          &attempt, as: canceled ? .canceled : .abandoned,
          reason: canceled ? .canceledBySubmitter : .specExpired, at: now, in: connection)
        try applyExpected(
          canceled ? .neverRanCanceled : .neverRanExpired, to: &job, attempt: attempt.number,
          node: attempt.nodeID, at: now, in: connection)
      }
      wakeWaiters()
      throw .staleAttempt
    }
    guard attempt.state == .offered else { throw .staleAttempt }
    if now > job.expiresAt {
      try write { connection in
        var job = job
        var attempt = attempt
        try end(&attempt, as: .abandoned, reason: .specExpired, at: now, in: connection)
        try applyExpected(
          .specExpired, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
      }
      wakeWaiters()
      throw .jobExpired
    }
    if now > attempt.offerExpiresAt {
      try abandon(attempt, of: job, reason: .offerTimedOut, at: now)
      throw .offerExpired
    }
    if let refusal = clockRefusal(of: attempt.nodeID) {
      try abandon(attempt, of: job, reason: .clockOffset, at: now)
      throw refusal
    }
    // Refused before it ran: the job goes back to the queue for a node that may run it.
    do {
      try authorize(
        .nodeJobsRun, request, attributes: Self.runAttributes(of: job, labels: Set(request.signer.labels)))
    } catch {
      try abandon(attempt, of: job, reason: .startNotPermitted, at: now)
      throw error
    }
    if let shortfall = try read({
      try Self.capacityShortfall(of: attempt.nodeID, under: request.trust.roster, in: $0)
    }) {
      try abandon(attempt, of: job, reason: shortfall, at: now)
      throw shortfall == .overCapacity ? .overCapacity : .rosterCapExceeded
    }
    let started = try accept(request) { connection, _ in
      var job = job
      var attempt = attempt
      attempt.state = .running
      attempt.startedAt = now
      try connection.updateAttempt(attempt)
      try applyExpected(
        .started, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
      return try record(job, in: connection)
    }
    guard let started else { throw .object(.replayed) }
    // The node holds one unstarted offer fewer.
    wakeWaiters()
    return started
  }

  private func abandon(
    _ attempt: AttemptRow, of job: JobRow, reason: TransitionReason, at now: Int64
  ) throws(QueueRejection) {
    try write { connection in
      var job = job
      var attempt = attempt
      try end(&attempt, as: .abandoned, reason: reason, at: now, in: connection)
      try applyExpected(
        .offerAbandoned(reason), to: &job, attempt: attempt.number, node: attempt.nodeID, at: now,
        in: connection)
    }
    wakeWaiters()
  }

  // MARK: Result

  /// Records how an attempt ended, as its node reports it.
  public nonisolated func report(
    _ encoded: Data, jobID: String, attempt: Int64
  ) async throws(QueueRejection) -> JobRecord {
    let request = try gate.check(encoded, as: .attemptResult, from: [.node], body: ResultBody.self)
    do {
      try request.body.validated()
    } catch {
      throw QueueRejection(error)
    }
    guard request.body.jobID == jobID, request.body.attempt == attempt else { throw .pathBodyMismatch }
    return try await report(request)
  }

  func report(_ request: CheckedRequest<ResultBody>) throws(QueueRejection) -> JobRecord {
    try requireCheckedUnderCurrentRoster(request)
    try refreshPolicy()
    try authorize(.nodeResultsReport, request, attributes: RequestAttributes())
    let reference = AttemptReference(jobID: request.body.jobID, attempt: request.body.attempt)
    let (job, attempt) = try nodeAttempt(reference, node: request.signer.id)
    if request.isRepeat { return try repeatedResult(request, job: job, attempt: attempt) }
    let outcome = request.body.outcome
    let now = self.now
    // Anything but a refusal says the node ran the attempt; if it was never told `started`, that breaks the
    // worker contract, whether or not the result can be taken.
    let toldStarted = try read { try $0.wasToldStarted(job: job.id, attempt: attempt.number) }
    let unacknowledged = !toldStarted && outcome != .refused
    let late = attempt.state == .lost
    let refusedForTheClock = outcome == .refused && request.body.reason == ResultBody.clockRefusedReason
    if let rejection = Self.rejection(
      of: outcome, reason: request.body.reason, for: attempt, of: job, toldStarted: toldStarted, at: now)
    {
      if unacknowledged,
        let alert = try write({ try violation(by: attempt.nodeID, of: attempt, at: now, in: $0) })
      {
        alerts(alert)
      }
      throw rejection
    }
    var raised: [QueueAlert] = []
    let updated = try accept(request) { connection, _ in
      var job = job
      var attempt = attempt
      if unacknowledged, let alert = try violation(by: attempt.nodeID, of: attempt, at: now, in: connection) {
        raised.append(alert)
      }
      if late {
        let event: QueueEvent
        if outcome == .refused {
          // It never ran, on its node's signed word: the job goes where it was headed, and never to that node,
          // unless the node refused it only for its clock.
          if !refusedForTheClock { try refuse(job.id, by: attempt.nodeID, at: now, in: connection) }
          // Never queued again on the word of a node told to start it, which is taken only past the expiry.
          event =
            job.cancelObject != nil
            ? .lateRefusalCanceled
            : toldStarted || now > job.expiresAt ? .lateRefusalExpired : .lateRefusal
        } else {
          event = .lateResult(outcome)
        }
        try applyExpected(
          event, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
        attempt.resultObject = request.encoded
        try connection.updateAttempt(attempt)
      } else if outcome == .refused, toldStarted {
        // Told to start but never begun, as its node says, once the spec has expired: it never ran, and the job
        // ends, canceled if a cancel is pending.
        try end(
          &attempt, as: .refused, reason: .refusedByWorker, at: now, result: request.encoded, in: connection)
        try applyExpected(
          .refusedAfterExpiry, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now,
          in: connection)
      } else if outcome == .refused, job.state == .cancelRequested {
        // Never ran, as its node says, with a cancel or the spec's expiry pending: that ends the job.
        try end(
          &attempt, as: .refused, reason: .refusedByWorker, at: now, result: request.encoded, in: connection)
        try applyExpected(
          job.cancelObject == nil ? .neverRanExpired : .neverRanCanceled, to: &job, attempt: attempt.number,
          node: attempt.nodeID, at: now, in: connection)
      } else if refusedForTheClock {
        // Not taken while the node's clock refuses new work: offered again at once and, like a start not
        // permitted, never counted toward excluding the node.
        try end(
          &attempt, as: .abandoned, reason: .clockRefused, at: now, result: request.encoded, in: connection)
        try applyExpected(
          .offerAbandoned(.clockRefused), to: &job, attempt: attempt.number, node: attempt.nodeID, at: now,
          in: connection)
      } else if outcome == .refused {
        try refuse(job.id, by: attempt.nodeID, at: now, in: connection)
        try end(
          &attempt, as: .refused, reason: .refusedByWorker, at: now, result: request.encoded, in: connection)
        try applyExpected(
          .refused, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
      } else {
        try applyExpected(
          .result(outcome), to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
        let (state, reason): (AttemptState, TransitionReason) =
          switch outcome {
          case .succeeded: (.succeeded, .succeeded)
          case .failed: (.failed, .jobFailed)
          case .canceled: (.canceled, job.stateReason)
          case .infrastructureFailure, .refused: (.failed, .infrastructureFailure)
          }
        try end(&attempt, as: state, reason: reason, at: now, result: request.encoded, in: connection)
      }
      return try record(job, in: connection)
    }
    guard let updated else { return try repeatedResult(request, job: job, attempt: attempt) }
    raised.forEach(alerts)
    wakeWaiters()
    return updated
  }

  /// Why a result cannot be taken for the attempt in its current state, or nil if it can. A running attempt its
  /// node was never told to start (a held offer it was told to stop) may still be refused; one it was told to start,
  /// only for the spec's expiry, once it has passed.
  private static func rejection(
    of outcome: Outcome, reason: String?, for attempt: AttemptRow, of job: JobRow, toldStarted: Bool,
    at now: Int64
  ) -> QueueRejection? {
    // A node told to start an attempt may have run it, so its word that it never did is taken only once no worker
    // begins it any more, past the spec's expiry, and only when that is its reason. Taking it ends the job: it is
    // never queued again on that word.
    let refusalTaken = !toldStarted || (now > job.expiresAt && reason == ResultBody.jobExpiredReason)
    switch attempt.state {
    case .offered: return outcome == .refused ? nil : .outcomeNotAllowed
    case .running:
      guard outcome == .refused, toldStarted else { return nil }
      return refusalTaken ? nil : .outcomeNotAllowed
    case .lost where job.state == .outcomeUnknown:
      // Whether a side-effects job ran is exactly what its node can still tell; nothing else would resolve it.
      // A late result moves the job on, so it is taken once; the schema refuses a second as well. `refused`
      // says it never ran.
      return [.succeeded, .failed, .canceled].contains(outcome) || (outcome == .refused && refusalTaken)
        ? nil : .outcomeNotAllowed
    default: return .staleAttempt
    }
  }

  private func repeatedResult(
    _ request: CheckedRequest<ResultBody>, job: JobRow, attempt: AttemptRow
  ) throws(QueueRejection) -> JobRecord {
    guard attempt.resultObject.flatMap({ try? SignedObject(parsing: $0).contentHash }) == request.contentHash
    else { throw .object(.replayed) }
    return try read { try record(job, in: $0) }
  }

  /// The attempt, which must be the requesting node's.
  private func nodeAttempt(
    _ reference: AttemptReference, node: String
  ) throws(QueueRejection) -> (JobRow, AttemptRow) {
    try read { connection in
      guard let id = Data(lowercaseHex: reference.jobID, count: 32), let job = try connection.job(id),
        let attempt = try connection.attempt(job: id, number: reference.attempt)
      else { throw QueueRejection.notFound }
      guard attempt.nodeID == node else { throw QueueRejection.notOwn }
      return (job, attempt)
    }
  }

  /// Refuses a claim or heartbeat signed no later than its node's floor: the latest `issued_at` of one the
  /// coordinator took from that node before a reset of its mark. Its clock ran ahead before that reset and pruned
  /// the replay records it held then, so nothing else tells a copy from the first: a copied claim would draw an offer
  /// its node never sees, and a copied heartbeat would be acted on as the next. A heartbeat whose `clock` names a
  /// reset of its node signed since the coordinator's latest was applied, itself signed since too, is taken all the
  /// same: nothing signed before can name that reset, and a copy of one signed since meets its replay record.
  private func requireAboveItsNodesFloor<Body>(
    _ request: CheckedRequest<Body>, reporting clock: HeartbeatClock?
  ) throws(QueueRejection) {
    guard try isAboveItsNodesFloor(request, reporting: clock) else { throw .signedBeforeReset }
  }

  private func isAboveItsNodesFloor<Body>(
    _ request: CheckedRequest<Body>, reporting clock: HeartbeatClock?
  ) throws(QueueRejection) -> Bool {
    let node = request.signer.id
    let issuedAt = request.object.header.issuedAt
    guard let floor = try read({ try RequestFloorStore.floor(of: node, in: $0) }), issuedAt <= floor else {
      return true
    }
    guard let latest = latestClockReset(), issuedAt >= latest.appliedAt, let named = clock?.appliedReset,
      let reset = try read({ try $0.clockReset(withHash: named) })
    else { return false }
    return reset.nodeID == node && reset.issuedAt >= latest.appliedAt
  }

  // MARK: Heartbeat

  /// The longest a heartbeat stays fresh after it is signed: its longest lifetime, then the clock tolerance past its
  /// expiry. A frame of a session that opened no later than this after its session's previous frame was sealed no
  /// earlier than this ago, so it is as recent evidence of its peer as any heartbeat the coordinator takes.
  public static let heartbeatFreshness = Duration.seconds(
    (JobObjects.maximumLifetimes[.heartbeat] ?? 0) + SignedObjectVerifier.clockTolerance)

  /// What a heartbeat may be refused for and still count toward its node's liveness when a recent frame of the
  /// node's own session carried it: its time alone. The verifier refuses for either only once every signature has
  /// verified, since it checks the signatures before freshness (docs/spec/signed-object.md).
  static let creditedInASession: Set<SignedObjectRejection> = [.expired, .notYetValid]

  /// Records a node's liveness and capacity, and answers each attempt it lists, in the order listed.
  ///
  /// - Parameter peer: the session's peer when the heartbeat came in a frame of a session the coordinator answers,
  ///   which opened no later than ``heartbeatFreshness`` after its session's previous frame by the coordinator's
  ///   monotonic clock; nil otherwise. Such a heartbeat refused only for its time may count toward the peer's
  ///   liveness (``creditFromSession(_:signedBy:refusedFor:verifiedUnder:peer:)``), and is refused all the same.
  public nonisolated func heartbeat(
    _ encoded: Data, inRecentFrameOf peer: String? = nil
  ) async throws(QueueRejection) -> HeartbeatReply {
    guard let trust = gate.roster.current else { throw .rosterUnavailable }
    let request: CheckedRequest<HeartbeatBody>
    do throws(QueueRejection) {
      request = try gate.check(encoded, as: .heartbeat, from: [.node], body: HeartbeatBody.self, under: trust)
    } catch .object(let rejection) where Self.creditedInASession.contains(rejection) {
      // Its header and signers alone: nothing of its body is read, so nothing it says is taken.
      if let peer, let object = try? SignedObject(parsing: encoded) {
        await creditFromSession(
          object.header, signedBy: object.signatures.map(\.signer), refusedFor: rejection,
          verifiedUnder: trust.roster, peer: peer)
      }
      throw .object(rejection)
    }
    do {
      try request.body.capacity.validated()
    } catch {
      throw QueueRejection(error)
    }
    guard request.body.running.allSatisfy({ $0.attempt > 0 }) else {
      throw .invalidBody("attempt numbers start at 1")
    }
    var seen: Set<AttemptReference> = []
    let listed = request.body.running.filter { seen.insert($0).inserted }
    guard listed.count <= QueuePolicy.maximumListedAttempts else {
      throw .invalidBody("running lists at most \(QueuePolicy.maximumListedAttempts) attempts")
    }
    do {
      try request.body.clock.validated(issuedAt: request.object.header.issuedAt)
    } catch {
      throw QueueRejection(error)
    }
    return try await heartbeat(request, listing: listed)
  }

  func heartbeat(
    _ request: CheckedRequest<HeartbeatBody>, listing listed: [AttemptReference]
  ) throws(QueueRejection) -> HeartbeatReply {
    try requireCheckedUnderCurrentRoster(request)
    guard !request.isRepeat else { throw .object(.replayed) }
    try refreshPolicy()
    try makeUpForRefusals()
    try authorize(.nodeHeartbeat, request, attributes: RequestAttributes())
    let node = request.signer.id
    let labels = Set(request.signer.labels)
    let refusal = { [self] (job: JobRow, connection: Connection) throws -> TransitionReason? in
      if clockOffsets.standing(of: node) == .refused { return .clockOffset }
      let attributes = Self.runAttributes(of: job, labels: labels)
      guard decision(.nodeJobsRun, request, attributes: attributes) == .allowed else {
        return .startNotPermitted
      }
      return try Self.capacityShortfall(of: node, under: request.trust.roster, in: connection)
    }
    let issuedAt = request.object.header.issuedAt
    let clock = request.body.clock
    let known = try read { try $0.node(node) }
    // A node whose clock was ahead when it signed its last heartbeat is accepted earlier than that only once it
    // reports a reset held for it applied (docs/spec/time.md, "Reset").
    if let known, issuedAt < known.lastHeartbeatIssuedAt,
      try !read({ try acceptsAfterReset(from: node, reporting: clock, in: $0) })
    {
      creditIfSetBack(request, known: known)
      throw .staleHeartbeat
    }
    // After the stale check, whose refusal relays the reset a node behind its own mark needs to be taken again.
    try requireAboveItsNodesFloor(request, reporting: clock)
    let wasSuspect = known.map { $0.liveness != .alive } ?? false
    let now = self.now
    clockOffsets.heard(node, at: elapsed())
    let replies = try accept(request) { connection, _ in
      // Signed after every claim and heartbeat taken from the node before, the claim that drew each of its held
      // offers among them, which raised the latest: only such a heartbeat speaks for what the node holds now.
      let latest = try RequestFloorStore.latest(of: node, in: connection)
      let signedAfterAllTaken = latest.map { issuedAt > $0 } ?? true
      try connection.saveNode(
        NodeRow(
          nodeID: node, lastHeartbeatIssuedAt: issuedAt, lastHeartbeatReceivedAt: now,
          capacity: request.body.capacity, liveness: .alive))
      try RequestFloorStore.raise(node, to: issuedAt, in: connection)
      try recordClockResetReports(from: node, reporting: clock, issuedAt: issuedAt, at: now, in: connection)
      // Attempts the node does not list are left alone: their results may still be on the way.
      let replies = try listed.map { reference in
        try reply(
          to: reference, from: node, wasSuspect: wasSuspect, refusal: refusal, at: now, in: connection)
      }
      // A held offer the node does not list never ran: what was pending applies, a cancel first, and
      // otherwise it can go to another node now. A heartbeat signed no later than the claim that drew it may
      // have been signed before the node had it, so it leaves the offer held (docs/spec/job-queue.md).
      for attempt in try signedAfterAllTaken ? connection.heldOffers(on: node, at: now) : [] {
        try endUnstarted(attempt, otherwise: .offerTimedOut, at: now, in: connection)
      }
      return replies
    }
    guard let replies else { throw .object(.replayed) }
    endCreditedLiveness(of: node, .heartbeatTaken)
    wakeWaiters()
    let (prekey, reset) = try read { connection in
      (
        try servedPrekey(of: node, under: request.trust.roster, at: now, in: connection),
        try relayedClockReset(to: node, reporting: clock, at: now, in: connection)
      )
    }
    return HeartbeatReply(
      node: node, clock: clock, clockLimits: clockOffsetLimits(for: node, under: request.trust.roster),
      attempts: replies, maximumClaimWait: policy.maximumClaimWait,
      roster: try delivery(after: request.object.header.rosterVersion), prekeyID: prekey?.prekeyID,
      clockReset: reset)
  }

  /// The states of a guard whose system clock is behind its mark: within the backwards limit, and past it.
  private static let setBackStates: Set<HeartbeatClockState> = [.holding, .behind]

  /// Counts a heartbeat refused as stale toward its node's liveness when its signed `clock` shows the node's clock
  /// set back: `holding` or `behind` a mark at or past `known`'s last heartbeat taken, so its guard had read a time
  /// at or past that heartbeat's, and this one was signed earlier. Nothing else of it is taken: not its capacity,
  /// attempts, time or clock, which a heartbeat signed by a clock set back cannot speak for (docs/spec/job-queue.md,
  /// "Node liveness"). It is recorded as seen, so a copy is a repeat; one at or below its node's floor may itself
  /// be a copy whose record a clock that ran ahead pruned, and a node already lost stays lost until a heartbeat is
  /// taken, so neither counts for anything, nor does one that expired since it was checked. A credit that cannot be
  /// recorded is logged and counted, and the refusal stands as it is.
  private func creditIfSetBack(_ request: CheckedRequest<HeartbeatBody>, known: NodeRow) {
    let node = request.signer.id
    let lastTaken = known.lastHeartbeatIssuedAt
    let clock = request.body.clock
    do throws(QueueRejection) {
      guard known.liveness != .lost, Self.setBackStates.contains(clock.state),
        clock.highWater >= lastTaken, try isAboveItsNodesFloor(request, reporting: clock)
      else { return }
      let now = self.now
      guard try accept(request, { connection, _ in try connection.heard(from: node, at: now) }) != nil else {
        return
      }
      countCredited(from: node, on: .mark)
      notices(
        .heartbeatCredited(
          node: node, issuedAt: request.object.header.issuedAt, lastTaken: lastTaken,
          highWater: clock.highWater))
      creditedLiveness(of: known)
    } catch .object(.expired), .object(.signerExpired) {
      // Expired since it was checked: as for a copy recorded first, there is nothing to credit, and nothing failed.
      return
    } catch {
      countCreditFailed(from: node)
      notices(.heartbeatCreditFailed(node: node, reason: error.reason))
    }
  }

  /// Counts a heartbeat that `rejection`, `expired` or `not_yet_valid`, refused toward the liveness of `peer`, whose
  /// recent session frame carried it, when the heartbeat speaks for `peer` alone and `peer` may heartbeat now
  /// (docs/spec/job-queue.md, "Node liveness"). The frame is the evidence: only the peer can have sealed it, after it
  /// opened the frame before. The heartbeat is the peer's own when the peer signed every signature it carries, which
  /// all verified under `roster`, as such a refusal follows them; that must still be the roster held, as the peer's
  /// entry may have changed since. The peer must be an active, unexpired node holding `node.heartbeat` in it now,
  /// which the verifier never reached; and a node known and not lost, which stays lost until a heartbeat is taken.
  ///
  /// It is handed the heartbeat's header and signers, never its body: nothing the heartbeat says, its clock, capacity
  /// or attempts, is read, and the credit writes only when the node was last heard from. It records nothing against
  /// replay: the session refuses a copy of its frame. A credit that cannot be recorded is logged and counted.
  func creditFromSession(
    _ header: SignedObjectHeader, signedBy signers: [SignerReference],
    refusedFor rejection: SignedObjectRejection, verifiedUnder roster: VerifiedRoster, peer: String
  ) {
    let signer = SignerReference.rosterKey(peer)
    guard Self.creditedInASession.contains(rejection), header.objectType == .heartbeat,
      header.signer == signer, signers.allSatisfy({ $0 == signer }),
      let current = gate.roster.current?.roster, current.contentHash == roster.contentHash
    else { return }
    let now = self.now
    guard Self.isActive(peer, in: current, at: now),
      current.document.identities.first(where: { $0.id == peer })?.kind == .node,
      decided(
        .nodeHeartbeat,
        GrantEvaluator(roster: current).holds(.nodeHeartbeat, by: peer, evidence: .none, at: now))
        == .allowed
    else { return }
    let known: NodeRow?
    do throws(QueueRejection) {
      known = try write { connection -> NodeRow? in
        guard let known = try connection.node(peer), known.liveness != .lost else { return nil }
        try connection.heard(from: peer, at: now)
        return known
      }
    } catch {
      countCreditFailed(from: peer)
      notices(.heartbeatCreditFailed(node: peer, reason: error.reason))
      return
    }
    guard let known else { return }
    countCredited(from: peer, on: .session)
    notices(.heartbeatCreditedInSession(node: peer, issuedAt: header.issuedAt, reason: rejection.rawValue))
    creditedLiveness(of: known)
  }

  /// A node credited since its last heartbeat taken: when that heartbeat was received, and whether
  /// `node_liveness_credited` is raised for it.
  struct CreditedLiveness {
    let lastTakenAt: Int64
    var raised = false
  }

  /// Notes a credit to the node `known` was before it: on the first since its last heartbeat taken, it was last heard
  /// from then.
  private func creditedLiveness(of known: NodeRow) {
    if credited[known.nodeID] == nil {
      credited[known.nodeID] = CreditedLiveness(lastTakenAt: known.lastHeartbeatReceivedAt)
    }
  }

  /// Raises `node_liveness_credited` once for each node of `rows` credited since its last heartbeat taken that would
  /// be lost but for the credits: silent since that heartbeat, or since `silentSince`, whichever is later, for longer
  /// than the lost window, and not lost. A node lost ends its episode.
  private func checkCreditedLiveness(among rows: [NodeRow], at now: Int64, silentSince: Int64) {
    for row in rows {
      guard let held = credited[row.nodeID] else { continue }
      guard row.liveness != .lost else {
        endCreditedLiveness(of: row.nodeID, .nodeLost)
        continue
      }
      let silence = now - max(held.lastTakenAt, silentSince)
      guard !held.raised, silence > policy.nodeLostAfter else { continue }
      credited[row.nodeID]?.raised = true
      alerts(
        .nodeLivenessCredited(
          node: row.nodeID, silentSeconds: silence, lostAfterSeconds: policy.nodeLostAfter))
    }
    publishCreditedLiveness()
  }

  /// Ends the node's credited episode, noting it when `node_liveness_credited` was raised for it.
  private func endCreditedLiveness(of node: String, _ reason: CreditedLivenessEnd) {
    guard let ended = credited.removeValue(forKey: node), ended.raised else { return }
    notices(.nodeLivenessCreditedCleared(node: node, reason: reason))
    publishCreditedLiveness()
  }

  private func publishCreditedLiveness() {
    metrics.set(
      MetricCatalog.nodeLivenessCreditedNodes, to: Double(credited.values.count(where: \.raised)))
  }

  /// Ends an offer that never started: what was pending applies, a cancel first, then the spec's expiry, and
  /// otherwise `reason`, which requeues it.
  private func endUnstarted(
    _ attempt: AttemptRow, otherwise reason: TransitionReason, at now: Int64, in connection: Connection
  ) throws {
    var attempt = attempt
    guard var job = try connection.job(attempt.jobID) else { throw CorruptRow() }
    let (state, reason, event): (AttemptState, TransitionReason, QueueEvent) =
      if job.state == .cancelRequested {
        (.canceled, .canceledBySubmitter, .neverRanCanceled)
      } else if now > job.expiresAt {
        (.abandoned, .specExpired, .specExpired)
      } else {
        (.abandoned, reason, .offerAbandoned(reason))
      }
    try end(&attempt, as: state, reason: reason, at: now, in: connection)
    try applyExpected(event, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
  }

  // MARK: Clock standing

  /// The limits `node`'s clock offset is judged by under `roster`: a vault node's tightened by the vault's.
  nonisolated func clockOffsetLimits(for node: String, under roster: VerifiedRoster) -> ClockOffsetLimits {
    clockOffsetLimits.limits(vaultNode: roster.document.vaultNodes.contains(node))
  }

  /// The refusal of a claim or start from `node` while its clock standing is `refused`; nil otherwise.
  private nonisolated func clockRefusal(of node: String) -> QueueRejection? {
    guard clockOffsets.standing(of: node) == .refused, let figures = clockOffsets.figures(of: node) else {
      return nil
    }
    return .clockOffsetExceeded(figures)
  }

  /// Refuses a claim from `node` while its clock standing is `refused`, counted.
  private nonisolated func requireClockNotRefused(_ node: String) throws(QueueRejection) {
    guard let refusal = clockRefusal(of: node) else { return }
    countWithheld(from: node)
    throw refusal
  }

  /// Carries out a move of a node's clock standing (docs/spec/time.md, "Limits"): logged, and raised when to
  /// `warning` or `refused`. Into `refused`, its waiting claims end with no work and every offer it holds ends
  /// `clock_offset`, requeued with no retry counted and no exclusion, but a held side-effects offer, left to the
  /// node's next heartbeat (docs/spec/job-queue.md, "Offers that lapse"); what it runs is left alone. Out of a standing
  /// that withholds work, its waiting claims look again.
  package func clockStandingChanged(_ change: ClockStandingChange) {
    notices(
      .clockStandingChanged(node: change.node, from: change.from, to: change.to, figures: change.figures))
    switch change.to {
    case .warning: alerts(.clockOffsetWarning(node: change.node, figures: change.figures))
    case .refused: alerts(.clockOffsetRefused(node: change.node, figures: change.figures))
    case .ok, .unmeasured: break
    }
    if change.to == .refused {
      for (id, waiter) in waiters where waiter.node == change.node && !waiter.expired {
        countWithheld(from: change.node)
        expire(id)
      }
      let now = self.now
      do {
        try write { connection in
          for attempt in try connection.offers(on: change.node) {
            guard let job = try connection.job(attempt.jobID) else { throw CorruptRow() }
            // A held side-effects offer the node may have run waits for its next heartbeat, as always.
            guard try !isHeld(attempt, of: job, at: now, in: connection) else { continue }
            try endUnstarted(attempt, otherwise: .clockOffset, at: now, in: connection)
          }
        }
      } catch {
        // Each still ends when the node lists it or starts it, or when it times out.
        notices(.clockOffsetOffersKept(node: change.node, reason: error.reason))
      }
    }
    do {
      checkClockAlerts(alive: Self.alive(try read { try $0.nodes() }))
    } catch {
      // Left as it was rather than counting nodes that may not be alive; the sweep checks it again.
      notices(.metricsRefreshFailed(reason: error.reason))
    }
    // The node's own claims look again out of a standing that withholds work, and others for the jobs requeued.
    wakeWaiters()
  }

  /// The nodes alive among `rows`: neither suspect nor lost.
  static func alive(_ rows: [NodeRow]) -> Set<String> {
    Set(rows.filter { $0.liveness == .alive }.map(\.nodeID))
  }

  /// Raises `clock_offset_refused_share` once more than its share of the `alive` nodes measured stand `refused`, with
  /// enough measured, and notes when they fall back to it; `node_clock_refused_share_firing` follows. Only an alert:
  /// it changes no standing.
  func checkRefusedShare(alive: Set<String>) {
    let tally = clockOffsets.tally(among: alive)
    let reached =
      tally.measured >= clockOffsetLimits.refusedShareMinimumNodes
      && tally.refused * 100 > clockOffsetLimits.refusedSharePercent * tally.measured
    guard reached != refusedShareRaised else { return }
    refusedShareRaised = reached
    metrics.set(MetricCatalog.nodeClockRefusedShareFiring, to: reached ? 1 : 0)
    if reached {
      alerts(
        .clockOffsetRefusedShare(
          refused: tally.refused, measured: tally.measured,
          medianOffsetMilliseconds: tally.medianOffsetMilliseconds))
    } else {
      notices(.clockOffsetRefusedShareCleared(refused: tally.refused, measured: tally.measured))
    }
  }

  /// Checks the alerts that count the `alive` nodes by their clock standing.
  func checkClockAlerts(alive: Set<String>) {
    checkRefusedShare(alive: alive)
    checkUnmeasured(alive: alive)
  }

  /// Notes each of the `alive` nodes heard `unmeasured` for longer than ``clockUnmeasuredAfter``, once, and
  /// raises `clock_unmeasured_nodes` when the first is, noting when none is left;
  /// `node_clock_unmeasured_firing` follows. Checks nothing while the clock refuses new work.
  private func checkUnmeasured(alive: Set<String>) {
    guard let takingWorkSince = clockRefusals().takingWorkSince else { return }
    // Heartbeats were refused while the clock refused work, so that time says nothing of a node.
    if takingWorkSince != unmeasuredTimedSince {
      unmeasuredTimedSince = takingWorkSince
      clockOffsets.restartUnmeasuredTimes(at: elapsed())
    }
    let left = clockOffsets.leftUnmeasured(
      among: alive, longerThan: .seconds(clockUnmeasuredAfter), at: elapsed())
    for (node, duration) in left.unreported {
      notices(
        .nodeClockUnmeasured(
          node: node, unmeasuredSeconds: duration.components.seconds, afterSeconds: clockUnmeasuredAfter))
    }
    metrics.set(MetricCatalog.nodeClockUnmeasuredNodes, to: Double(left.count))
    let reached = left.count > 0
    guard reached != unmeasuredRaised else { return }
    unmeasuredRaised = reached
    metrics.set(MetricCatalog.nodeClockUnmeasuredFiring, to: reached ? 1 : 0)
    if reached {
      alerts(.clockUnmeasuredNodes(nodes: Int64(left.count)))
    } else {
      notices(.clockUnmeasuredNodesCleared)
    }
  }

  /// The most raw roster bytes one heartbeat reply carries; at least one roster goes whatever its size.
  static let rosterDeliveryBudget = 1 << 20

  /// The rosters newer than `version`, the current version and the checkpoint, for a node signing under
  /// `version`.
  func delivery(after version: UInt64) throws(QueueRejection) -> RosterDelivery {
    guard let roster = gate.roster.current?.roster else { throw .rosterUnavailable }
    return RosterDelivery(
      rosters: try read {
        try RosterStore.rosters(after: version, budget: Self.rosterDeliveryBudget, in: $0)
      },
      rosterVersion: roster.rosterVersion, checkpoint: checkpoint?.encoded)
  }

  /// For a heartbeat or directory request refused after its signatures verified, the rosters its reply would have
  /// carried, so one refused for a roster change can apply the new roster before it sends the request again, and
  /// one signed under an epoch the fleet has left (an identity with no roster yet signs under 0) catches up. Only
  /// for a signer the current roster still lets read them (``mayCatchUp(_:under:at:)``): a suspended, revoked or
  /// expired identity is told the reason alone, and catches up once a roster reinstates it. Nil for every other
  /// refusal, which may answer anyone, and for a request outside its validity: the epoch is checked before the
  /// time, and a captured old request must not fetch rosters for ever. A directory request refused for its grants
  /// gets none: reading the rosters is what `roster.read` allows.
  public func delivery(forRefused request: Data, _ rejection: QueueRejection) -> RosterDelivery? {
    guard let header = verifiedRequest(request, refusedFor: rejection),
      header.validityRejection(at: now) == nil
    else { return nil }
    return try? delivery(after: header.rosterVersion)
  }

  /// The refusal to answer for a heartbeat or directory request: one that would carry rosters but is outside its
  /// validity on the coordinator's clock is refused for its time, `not_yet_valid` or `expired`, as the check at
  /// receipt would have refused it had the epoch not been checked first. A signer whose clock is out of step then
  /// learns that, instead of a reason it cannot act on without the rosters it is not sent. Every other refusal
  /// stands.
  public func refusal(forRefused request: Data, _ rejection: QueueRejection) -> QueueRejection {
    guard let header = verifiedRequest(request, refusedFor: rejection),
      let late = header.validityRejection(at: now)
    else { return rejection }
    return .object(late)
  }

  /// For a heartbeat refused `stale_heartbeat`, which carries rosters, the reset its answer would have relayed. A
  /// node whose clock ran ahead while the coordinator took its heartbeats is refused so until it applies one.
  public func clockReset(forRefused request: Data, _ rejection: QueueRejection) -> Data? {
    guard rejection == .staleHeartbeat, let header = verifiedRequest(request, refusedFor: rejection),
      header.validityRejection(at: now) == nil, case .rosterKey(let node) = header.signer,
      let object = try? SignedObject(parsing: request),
      let body = try? StrictJSONBody.decode(HeartbeatBody.self, from: object.body)
    else { return nil }
    let now = self.now
    return try? read { try relayedClockReset(to: node, reporting: body.clock, at: now, in: $0) }
  }

  /// The header of a heartbeat or directory request refused after its signatures verified, for a refusal that
  /// carries rosters, by a signer that may still read them.
  private func verifiedRequest(_ request: Data, refusedFor rejection: QueueRejection)
    -> SignedObjectHeader?
  {
    guard let header = try? SignedObject(parsing: request).header, let roster = gate.roster.current?.roster,
      Self.mayCatchUp(header, under: roster, at: now)
    else { return nil }
    switch (rejection, header.objectType) {
    case (.object(.signerNotActive), .heartbeat), (.object(.signerExpired), .heartbeat),
      (.object(.replayed), .heartbeat), (.object(.staleEpoch), .heartbeat), (.permissionDenied, .heartbeat),
      (.staleHeartbeat, .heartbeat), (.rosterChanged, .heartbeat),
      (.object(.signerNotActive), .directoryRequest), (.object(.signerExpired), .directoryRequest),
      (.object(.replayed), .directoryRequest), (.object(.staleEpoch), .directoryRequest),
      (.rosterChanged, .directoryRequest):
      return header
    default:
      return nil
    }
  }

  /// Whether the signer of a refused request may be sent the rosters: its entry in the coordinator's current
  /// roster, whatever roster it signed under, is active and unexpired, and is a `node` for a heartbeat, or holds
  /// `roster.read` for a directory request. The epoch is checked before the signer's standing, so this is checked
  /// here, whatever the request was refused for.
  static func mayCatchUp(_ header: SignedObjectHeader, under roster: VerifiedRoster, at now: Int64) -> Bool {
    guard case .rosterKey(let id) = header.signer, isActive(id, in: roster, at: now) else { return false }
    switch header.objectType {
    case .heartbeat:
      return roster.document.identities.first(where: { $0.id == id })?.kind == .node
    case .directoryRequest:
      return GrantEvaluator(roster: roster).evaluate(
        .rosterRead, by: id, attributes: RequestAttributes(), evidence: .none, at: now) == .allowed
    default:
      return false
    }
  }

  /// A side-effects offer its node may have in hand: lapsed, or its node suspect. Until the node's next
  /// heartbeat, a cancel or the spec's expiry only waits (docs/spec/job-queue.md, "Offers that lapse").
  private func isHeld(
    _ attempt: AttemptRow, of job: JobRow, at now: Int64, in connection: Connection
  ) throws -> Bool {
    guard job.schedule.retrySafety == .sideEffects, attempt.state == .offered else { return false }
    return try now > attempt.offerExpiresAt || connection.node(attempt.nodeID)?.liveness != .alive
  }

  /// Logs, once per attempt, that `node` reported a result for it without having been told `started`; the
  /// alert to raise if this is the first time.
  private func violation(
    by node: String, of attempt: AttemptRow, at now: Int64, in connection: Connection
  ) throws -> QueueAlert? {
    guard
      try connection.recordNodeEvent(
        node: node, job: attempt.jobID, attempt: attempt.number, reason: .startedWithoutAcknowledgment,
        at: now)
    else { return nil }
    uncommitted.append(.violation(node: node, reason: .startedWithoutAcknowledgment))
    return .startedWithoutAcknowledgment(
      node: node, jobID: attempt.jobID.lowercaseHex, attempt: attempt.number)
  }

  /// What the node may do with an attempt it lists. Listing an offer asks to start it, which its grants and
  /// capacity must allow. The coordinator stops work on its own word only for an attempt that is another node's, or
  /// superseded by a newer attempt or a terminal job, and logs each such fence once.
  private func reply(
    to reference: AttemptReference, from node: String, wasSuspect: Bool,
    refusal: (JobRow, Connection) throws -> TransitionReason?,
    at now: Int64, in connection: Connection
  ) throws -> AttemptReply {
    func reply(_ status: AttemptStatus) -> AttemptReply {
      AttemptReply(jobID: reference.jobID, attempt: reference.attempt, status: status)
    }
    guard let id = Data(lowercaseHex: reference.jobID, count: 32), var job = try connection.job(id),
      var attempt = try connection.attempt(job: id, number: reference.attempt)
    else { return reply(.stop(.unknownAttempt, cancelObject: nil)) }
    guard attempt.nodeID == node else {
      // Logged on the node: another submitter's history is not the place for this node's claims.
      if try connection.recordNodeEvent(
        node: node, job: id, attempt: attempt.number, reason: .fencedNotAssignedToNode, at: now)
      {
        uncommitted.append(.violation(node: node, reason: .fencedNotAssignedToNode))
      }
      return reply(.stop(.notAssignedToNode, cancelObject: nil))
    }
    let held =
      job.schedule.retrySafety == .sideEffects && (now > attempt.offerExpiresAt || wasSuspect)
    if attempt.state == .offered, job.state == .cancelRequested || (held && now > job.expiresAt) {
      // A held offer with a cancel or expiry pending: whether it runs is not known, so it is stopped, and
      // tracked as running until its node answers or its runtime deadline passes. It was never told `started`.
      attempt.state = .running
      attempt.startedAt = now
      try connection.updateAttempt(attempt)
      if job.state != .cancelRequested {
        try applyExpected(
          .stoppedAfterExpiry, to: &job, attempt: attempt.number, node: node, at: now, in: connection)
      }
    }
    if attempt.state == .offered {
      if now > job.expiresAt {
        try end(&attempt, as: .abandoned, reason: .specExpired, at: now, in: connection)
        try applyExpected(
          .specExpired, to: &job, attempt: attempt.number, node: node, at: now, in: connection)
      } else if now <= attempt.offerExpiresAt || job.schedule.retrySafety == .sideEffects {
        if let refusal = try refusal(job, connection) {
          // As a refused start: it was never told `started`, so it never ran.
          try end(&attempt, as: .abandoned, reason: refusal, at: now, in: connection)
          try applyExpected(
            .offerAbandoned(refusal), to: &job, attempt: attempt.number, node: node, at: now, in: connection)
          return reply(.withdrawn)
        }
        // Started while the offer stands, and late for a held side-effects offer, which no one else has had.
        attempt.state = .running
        attempt.startedAt = now
        try connection.updateAttempt(attempt)
        try applyExpected(
          .startedByHeartbeat, to: &job, attempt: attempt.number, node: node, at: now, in: connection)
        return reply(.started)
      } else {
        // As an offer timeout.
        try end(&attempt, as: .abandoned, reason: .offerTimedOut, at: now, in: connection)
        try applyExpected(
          .offerAbandoned(.offerTimedOut), to: &job, attempt: attempt.number, node: node, at: now,
          in: connection)
      }
    }
    let newest = try connection.nextAttemptNumber(of: id) - 1
    if job.state.isTerminal || attempt.number < newest {
      if try !connection.hasEvent(job: id, attempt: attempt.number, reason: .fencedSuperseded) {
        try connection.appendEvent(
          job: id, at: now, from: job.state, to: job.state, attempt: attempt.number, node: node,
          reason: .fencedSuperseded)
        uncommitted.append(.transition(to: job.state, reason: .fencedSuperseded))
      }
      return reply(attempt.startedAt == nil ? .withdrawn : .stop(.superseded, cancelObject: nil))
    }
    // Never told `started`, and no longer offered: nothing to stop, and nothing to run.
    if attempt.startedAt == nil { return reply(.withdrawn) }
    if attempt.state == .running, job.state == .cancelRequested {
      return reply(
        job.cancelObject.map { .stop(.canceled, cancelObject: $0) } ?? .stop(.jobExpired, cancelObject: nil))
    }
    return reply(.started)
  }

  // MARK: Roster

  /// Loads the stored roster chain at start (docs/operations.md, "Coordinator state"): re-verifies it from
  /// version 1 against the fleet trust, holds its head, checkpoint and relay admission record, then applies the
  /// head's policy and suspensions at once rather than at the first request. A roster that fails re-verification
  /// refuses the start, naming its version. A checkpoint or relay admission record that fails is not held, and
  /// raised.
  public func loadRoster() throws(RosterStartError) -> RosterLoad {
    let loaded: RosterLoad
    do {
      loaded = try rosters.load()
    } catch {
      throw .load(error)
    }
    if let refusal = loaded.checkpointRefusal {
      count(.rosterCheckpoint, .load, refusal.reason)
      alerts(.rosterCheckpointRefused(reason: refusal.reason, source: .load))
    }
    guard let held = loaded.held else { return loaded }
    gate.roster.replace(with: RosterHolder.Trust(roster: held.head, highestEpochSeen: held.highestEpochSeen))
    checkpoint = held.checkpoint
    do {
      try loadRelayAdmission(under: held.head)
      try refreshPolicy()
      try dropJobsOfInactiveSubmitters(under: held.head)
    } catch {
      throw .apply(version: held.head.rosterVersion, error)
    }
    checkSealing(.dropPrekeys) { () throws(QueueRejection) in try dropPrekeys(under: held.head, at: now) }
    return loaded
  }

  /// Adopts a signed `roster` as the successor of the current one (docs/spec/roster.md), or answers the same
  /// bytes already held with the state as it is. Checked outside the actor, like every request. Outside a session,
  /// `admission` bounds the check of its signatures, and its authority is charged as it is adopted, which charges no
  /// identity's budget; inside one, the session's request was charged, so it is nil.
  public nonisolated func publishRoster(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> RosterPublication {
    if try isStoredRoster(encoded) { return RosterPublication(state: try await rosterState(), adopted: nil) }
    let head = gate.roster.current?.roster
    let check = { () throws(QueueRejection) -> CheckedRoster? in try self.checkRoster(encoded, after: head) }
    guard let checked = try verifying(.publishRoster, by: admission, check) else {
      return RosterPublication(state: try await rosterState(), adopted: nil)
    }
    return try await adopt(checked, encoded: encoded, checkedAgainst: head, admission: admission)
  }

  /// Keeps a signed `roster-checkpoint` of the current roster if it is the newest, or answers the stored one
  /// again with the state as it is. Outside a session, `admission` bounds and charges it as it does a roster.
  public nonisolated func publishCheckpoint(
    _ encoded: Data, outsideASession admission: (any OutsideSessionAdmission)? = nil
  ) async throws(QueueRejection) -> RosterState {
    guard let head = gate.roster.current?.roster else { throw .rosterUnavailable }
    let check = { () throws(QueueRejection) -> CheckedCheckpoint? in
      try self.checkCheckpoint(encoded, of: head)
    }
    return try await adopt(
      try verifying(.publishRosterCheckpoint, by: admission, check), encoded: encoded, checkedAgainst: head,
      admission: admission)
  }

  public func rosterState() throws(QueueRejection) -> RosterState {
    guard let roster = gate.roster.current?.roster else { throw .rosterUnavailable }
    return RosterState(
      version: roster.rosterVersion, contentHash: roster.contentHash, epoch: roster.document.epoch,
      development: roster.acceptedUnderDevelopmentKey, checkpointIssuedAt: checkpoint?.issuedAt)
  }

  private func adopt(
    _ checked: CheckedRoster, encoded: Data, checkedAgainst head: VerifiedRoster?,
    admission: (any OutsideSessionAdmission)?
  ) throws(QueueRejection) -> RosterPublication {
    var checked = checked
    let current = gate.roster.current?.roster
    if current?.contentHash != head?.contentHash {
      // Another roster was adopted meanwhile: the same bytes are a repeat; anything else is checked again.
      guard !(try isStoredRoster(encoded)), let rechecked = try checkRoster(encoded, after: current) else {
        return RosterPublication(state: try rosterState(), adopted: nil)
      }
      checked = rechecked
    }
    let now = self.now
    let roster = try write { connection in
      // Its signers are the roster's authority, whatever identity names them.
      try admission?.charge(.authority)
      let roster: VerifiedRoster
      do {
        roster = try rosters.adopt(checked, in: connection, at: now)
      } catch let rejection as RosterRejection {
        throw QueueRejection.roster(rejection)
      }
      if roster.acceptedUnderDevelopmentKey {
        try connection.recordDevelopmentKeyAcceptance(
          signer: Self.developmentKeySigner, uniqueID: checked.object.header.uniqueID.bytes,
          objectType: .roster,
          at: now)
      }
      // A relay admission names the roster it lists, so none is held across a roster change.
      try connection.dropRelayAdmission()
      return roster
    }
    // Stored first, so memory is never ahead of the database.
    gate.roster.replace(with: RosterHolder.Trust(roster: roster, highestEpochSeen: roster.document.epoch))
    checkpoint = nil
    relayAdmission = nil
    if roster.document.relay == nil {
      relayAdmissionAwaitedSince = nil
    } else if relayAdmissionAwaitedSince == nil {
      relayAdmissionAwaitedSince = now
    }
    try refreshPolicy()
    try dropJobsOfInactiveSubmitters(under: roster)
    // The roster is adopted: a failure here is noticed, and the sweep drops the prekeys again.
    checkSealing(.dropPrekeys) { () throws(QueueRejection) in try dropPrekeys(under: roster, at: now) }
    // The roster may add grants, caps or labels that make waiting claims placeable.
    wakeWaiters()
    return RosterPublication(state: try rosterState(), adopted: roster)
  }

  private func adopt(
    _ checked: CheckedCheckpoint?, encoded: Data, checkedAgainst head: VerifiedRoster,
    admission: (any OutsideSessionAdmission)?
  ) throws(QueueRejection) -> RosterState {
    // A concurrent publication of the same bytes may have kept it since this one was checked: a repeat.
    guard var checked, !(try isStoredCheckpoint(encoded)) else { return try rosterState() }
    if let current = gate.roster.current?.roster, current.contentHash != head.contentHash {
      guard let rechecked = try checkCheckpoint(encoded, of: current) else {
        return try rosterState()
      }
      checked = rechecked
    }
    let now = self.now
    let adoption = try write { connection in
      try admission?.charge(.authority)
      let adoption: CheckpointAdoption
      do {
        adoption = try rosters.adoptCheckpoint(checked, in: connection, at: now)
      } catch let rejection as RosterCheckpointRejection {
        throw QueueRejection.checkpoint(rejection)
      }
      if adoption.checkpoint.acceptedUnderDevelopmentKey {
        try connection.recordDevelopmentKeyAcceptance(
          signer: Self.developmentKeySigner, uniqueID: checked.object.header.uniqueID.bytes,
          objectType: .rosterCheckpoint, at: now)
      }
      return adoption
    }
    if adoption.kept { checkpoint = adoption.checkpoint }
    return try rosterState()
  }

  /// The signer recorded for an object the development key signed. It is one of ``RosterIdentity/reservedIDs``, so
  /// no identity, whose requests are recorded under its own id, has it.
  static let developmentKeySigner = "development_key"

  private nonisolated func isStoredCheckpoint(_ encoded: Data) throws(QueueRejection) -> Bool {
    do {
      return try rosters.isStoredCheckpoint(encoded)
    } catch {
      throw .storeUnavailable
    }
  }

  private nonisolated func isStoredRoster(_ encoded: Data) throws(QueueRejection) -> Bool {
    do {
      return try rosters.isStored(encoded)
    } catch {
      throw .storeUnavailable
    }
  }

  /// Every check of a published roster as the successor of `head`; nil when the same bytes are stored by now. A
  /// refusal is raised before it is thrown.
  private nonisolated func checkRoster(
    _ encoded: Data, after head: VerifiedRoster?
  ) throws(QueueRejection) -> CheckedRoster? {
    do {
      return try rosters.check(encoded, after: head)
    } catch {
      // A concurrent publication of the same bytes adopted it after this one found it not stored: a repeat.
      if error == .object(.replayed), (try? isStoredRoster(encoded)) == true { return nil }
      // A roster naming a version the coordinator lacks was published out of order: the publisher holds the
      // versions before it (docs/spec/job-queue.md, "Rosters").
      let refusal: RosterRejection = error == .object(.rosterStale) ? .notBasedOnCurrentRoster : error
      let object = try? SignedObject(parsing: encoded)
      let claimed = object.flatMap { try? JSONDecoder().decode(RosterDocument.self, from: $0.body) }
      count(.roster, .publish, refusal.reason)
      let assessment = rosters.assess(error, of: encoded, after: head)
      if assessment.raisesAlert, isFirstRaise(of: object) {
        alerts(.rosterRefused(reason: refusal.reason, source: .publish, claimedVersion: claimed?.version))
      }
      if let fork = assessment.fork { alerts(.rosterForkDetected(fork)) }
      // Only a key holder learns which version the coordinator holds.
      if refusal == .notBasedOnCurrentRoster, assessment.followsSignatures, let object {
        throw .rosterOutOfOrder(basedOn: object.header.rosterVersion, current: head?.rosterVersion ?? 0)
      }
      throw .roster(refusal)
    }
  }

  /// Whether a refusal of `object` is raised now: not when the same object, by content hash, already was.
  nonisolated func isFirstRaise(of object: SignedObject?) -> Bool {
    guard let object else { return true }
    return raisedRefusals.withLock { $0.insert(object.contentHash) }
  }

  /// Counts a refusal. Only one after the signatures verified, and not of a copy of a genuine object (a
  /// mirrored ECDSA signature makes new bytes), is also raised: anyone who can reach the API can send the rest
  /// (docs/operations.md, "Observability").
  private nonisolated func count(_ objectType: ObjectType, _ source: RosterSource, _ reason: String) {
    metrics.increment(
      objectType == .roster
        ? MetricCatalog.rosterRejectionsTotal : MetricCatalog.rosterCheckpointRejectionsTotal,
      labels: [LabelValue(RosterSourceLabel(source)), LabelValue(Reason(token: reason))])
  }

  /// Every check of a published checkpoint of `head`; nil for the stored checkpoint again, byte for byte. A
  /// refusal is raised before it is thrown.
  private nonisolated func checkCheckpoint(
    _ encoded: Data, of head: VerifiedRoster
  ) throws(QueueRejection) -> CheckedCheckpoint? {
    if try isStoredCheckpoint(encoded) { return nil }
    do {
      return try rosters.checkCheckpoint(encoded, of: head)
    } catch {
      // A concurrent publication of the same bytes kept it after this one found it not stored: a repeat.
      if error == .object(.replayed), (try? isStoredCheckpoint(encoded)) == true { return nil }
      count(.rosterCheckpoint, .publish, error.reason)
      let assessment = rosters.assess(error, of: encoded, checkpointOf: head)
      if assessment.raisesAlert, isFirstRaise(of: try? SignedObject(parsing: encoded)) {
        alerts(.rosterCheckpointRefused(reason: error.reason, source: .publish))
      }
      if let fork = assessment.fork { alerts(.rosterForkDetected(fork)) }
      throw .checkpoint(error)
    }
  }

  /// Raises each staleness bound the roster has newly gone past; one the roster is back within can be raised
  /// again. The coordinator reports staleness but refuses nothing for it: it is not an acting verifier.
  private func raiseStaleness(at now: Int64) {
    guard let roster = gate.roster.current?.roster else { return }
    let staleness = RosterStaleness(roster: roster, checkpoint: checkpoint)
    for work in [WorkKind.secretBearing, .other] {
      let bound = staleness.bound(for: work)
      if staleness.permits(work, at: now) {
        staleBoundsRaised.remove(bound)
      } else if staleBoundsRaised.insert(bound).inserted {
        alerts(.rosterStale(ageSeconds: staleness.age(at: now), boundSeconds: bound))
      }
    }
  }

  /// Cancels the queued jobs of submitters the roster no longer has active (docs/permissions.md), as placement
  /// would on its next pass; a job accepted under a newer roster is left for that roster to judge.
  private func dropJobsOfInactiveSubmitters(under roster: VerifiedRoster) throws(QueueRejection) {
    let now = self.now
    try write { connection in
      for var job in try connection.dispatchableJobs(at: .max)
      where roster.rosterVersion >= job.rosterVersion && !Self.isActive(job.submitter, in: roster, at: now) {
        // A spec already expired ends as the sweep would end it.
        let event: QueueEvent = job.expiresAt < now ? .specExpired : .submitterNotActive
        try applyExpected(event, to: &job, attempt: nil, node: nil, at: now, in: connection)
      }
    }
  }

  // MARK: Sweep

  /// Applies what time alone decides: node liveness, spec expiry, offer timeouts, runtime deadlines, prekeys
  /// that expired or whose node did, and the retention of development-key acceptances, each by the policy in force
  /// now. Run every ``QueuePolicy/Tuning/sweepInterval`` seconds. Changes nothing while the clock refuses new work,
  /// and runs no sealing check: it would judge a clock the guard does not trust, and take the nodes whose
  /// heartbeats are refused for lost. It still raises a stale roster and reads the gauges, so what the coordinator
  /// reports stays current.
  public func sweep() throws(QueueRejection) {
    guard let takingWorkSince = clockRefusals().takingWorkSince else {
      raiseStaleness(at: now)
      sweepRelayAdmission(at: now)
      refreshMetrics(at: now)
      return
    }
    try refreshPolicy()
    try makeUpForRefusals()
    let now = self.now
    // Heartbeats were refused while the clock refused work, so silence counts from when it took work again.
    let silentSince = max(startedAt, takingWorkSince)
    raiseStaleness(at: now)
    sweepRelayAdmission(at: now)
    let requeued = try write { connection in
      try connection.pruneDevelopmentKeyAcceptances()
      try connection.sweepEnrollment(at: now)
      var requeued = false
      for var node in try connection.nodes() {
        let silence = now - max(node.lastHeartbeatReceivedAt, silentSince)
        let liveness: Liveness =
          silence > policy.nodeLostAfter ? .lost : silence > policy.nodeSuspectAfter ? .suspect : .alive
        guard liveness > node.liveness else { continue }
        node.liveness = liveness
        try connection.saveNode(node)
        for var attempt in try connection.liveAttempts(on: node.nodeID) {
          guard var job = try connection.job(attempt.jobID) else { throw CorruptRow() }
          if attempt.state == .offered, job.schedule.retrySafety == .sideEffects {
            // Held until the node says whether it ran it; lost first, nobody can say.
            guard liveness == .lost else { continue }
            try end(&attempt, as: .lost, reason: .nodeLost, at: now, in: connection)
            try applyExpected(
              .nodeLost, to: &job, attempt: attempt.number, node: node.nodeID, at: now, in: connection)
          } else if attempt.state == .offered {
            try end(&attempt, as: .abandoned, reason: .nodeSuspect, at: now, in: connection)
            try applyExpected(
              .offerAbandoned(.nodeSuspect), to: &job, attempt: attempt.number, node: node.nodeID, at: now,
              in: connection)
            requeued = true
          } else if liveness == .lost {
            try end(&attempt, as: .lost, reason: .nodeLost, at: now, in: connection)
            try applyExpected(
              .nodeLost, to: &job, attempt: attempt.number, node: node.nodeID, at: now, in: connection)
            requeued = requeued || job.state == .queued
          }
        }
      }
      // After liveness, so a held offer is judged by its node's liveness now.
      for var job in try connection.expiredJobs(at: now) {
        var live = try connection.liveAttempt(of: job.id)
        // A held offer's expiry waits for its node's next heartbeat.
        if let held = live, try isHeld(held, of: job, at: now, in: connection) { continue }
        if var offered = live {
          try end(&offered, as: .abandoned, reason: .specExpired, at: now, in: connection)
          live = offered
        }
        try applyExpected(
          .specExpired, to: &job, attempt: live?.number, node: live?.nodeID, at: now, in: connection)
      }
      for var attempt in try connection.expiredOffers(at: now) {
        guard var job = try connection.job(attempt.jobID) else { throw CorruptRow() }
        // A side-effects offer is held until its node's next heartbeat (docs/spec/job-queue.md).
        guard job.schedule.retrySafety != .sideEffects else { continue }
        try end(&attempt, as: .abandoned, reason: .offerTimedOut, at: now, in: connection)
        try applyExpected(
          .offerAbandoned(.offerTimedOut), to: &job, attempt: attempt.number, node: attempt.nodeID, at: now,
          in: connection)
        requeued = true
      }
      for var attempt in try connection.overdueAttempts(grace: policy.runtimeGrace, at: now) {
        guard var job = try connection.job(attempt.jobID) else { throw CorruptRow() }
        try end(&attempt, as: .lost, reason: .runtimeExceeded, at: now, in: connection)
        try applyExpected(
          .runtimeExceeded, to: &job, attempt: attempt.number, node: attempt.nodeID, at: now, in: connection)
        requeued = true
      }
      return requeued
    }
    if requeued { wakeWaiters() }
    if !credited.isEmpty {
      do throws(QueueRejection) {
        checkCreditedLiveness(among: try read { try $0.nodes() }, at: now, silentSince: silentSince)
      } catch {
        // Checked again at the next sweep.
        notices(.metricsRefreshFailed(reason: error.reason))
      }
    }
    // After the queue's own work, which a failure here must never hold up.
    if let roster = gate.roster.current?.roster { sweepSealing(under: roster, at: now) }
    refreshMetrics(at: now)
  }

  /// Pushes out every live attempt's offer timeout and runtime deadline by the guarded time the clock has refused
  /// new work since this was last done: no node could start, heartbeat or report meanwhile, so none is held to
  /// that time. Done before anything judges those deadlines or places an offer. Only an attempt offered, or
  /// started, before the clock last took work again lived through the refusal; one placed since, by a claim that
  /// waited through it, did not.
  private func makeUpForRefusals() throws(QueueRejection) {
    let refusals = clockRefusals()
    guard let resumed = refusals.takingWorkSince, refusals.refusedSeconds > refusedSecondsMadeUp else {
      return
    }
    let owed = refusals.refusedSeconds - refusedSecondsMadeUp
    try write { try $0.extendLiveAttempts(by: owed, before: resumed) }
    refusedSecondsMadeUp = refusals.refusedSeconds
  }

  // MARK: Scheduling policy

  /// Applies a signed `scheduling-tuning` (docs/spec/job-queue.md, "Tunable values"), or answers an identical
  /// repeat of the current one with the policy.
  public nonisolated func tune(_ encoded: Data) async throws(QueueRejection) -> SchedulingState {
    let request = try gate.check(
      encoded, as: .schedulingTuning, from: [.operatorDevice], body: SchedulingTuningBody.self)
    try request.body.validated()
    return try await tune(request)
  }

  func tune(_ request: CheckedRequest<SchedulingTuningBody>) throws(QueueRejection) -> SchedulingState {
    guard let roster = try refreshPolicy() else { throw .rosterUnavailable }
    try requireCheckedUnderCurrentRoster(request)
    try authorize(.scheduleTuningWrite, request, attributes: RequestAttributes())
    let head = try read { try $0.currentTuning() }
    // A copy checked before the first was recorded is not marked a repeat, but is the current tuning by now.
    if request.isRepeat || head?.applied.contentHash == request.contentHash {
      return try repeatedTuning(request, under: roster)
    }
    // A chain, as rosters have: an older object withheld and sent later cannot undo a newer one.
    guard request.body.previousHash == head?.applied.contentHash else { throw .tuningChainBroken }
    let bounds = roster.document.scheduling
    try request.body.settings.check(against: bounds, defaults: defaults)
    let computed = QueuePolicy.effective(defaults: defaults, bounds: bounds, tuning: request.body.settings)
      .policy
    let tuning = AppliedTuning(
      contentHash: request.contentHash, signer: request.signer.id, appliedAt: now, object: request.encoded)
    let applied = try accept(request) { connection, _ in
      try connection.appendTuning(
        tuning, previousHash: request.body.previousHash, uniqueID: request.object.header.uniqueID.bytes,
        rosterVersion: roster.rosterVersion)
      try connection.appendPolicyEvent(
        .tuningApplied, rosterVersion: roster.rosterVersion, tuningHash: tuning.contentHash,
        effective: computed.settings, bounds: bounds, at: tuning.appliedAt)
      return true
    }
    guard applied != nil else { return try repeatedTuning(request, under: roster) }
    inForce.withLock { $0 = computed }
    // A limit may have risen.
    wakeWaiters()
    return try schedulingState(under: roster)
  }

  /// Only the current tuning is answered again; any other object already seen is a replay.
  private func repeatedTuning(
    _ request: CheckedRequest<SchedulingTuningBody>, under roster: VerifiedRoster
  ) throws(QueueRejection) -> SchedulingState {
    guard try read({ try $0.currentTuning() })?.applied.contentHash == request.contentHash else {
      throw .object(.replayed)
    }
    return try schedulingState(under: roster)
  }

  /// The scheduling policy, if `principal`'s grants let it read it.
  public func schedulingState(for principal: String) throws(QueueRejection) -> SchedulingState {
    guard let roster = gate.roster.current?.roster else { throw .rosterUnavailable }
    return try schedulingState(for: principal, under: roster)
  }

  /// The process's metrics as of `collectedAt`, a Unix time the caller reads at raw time, as a scrape's is, with the
  /// nodes' reports held, if `principal`'s grants let it read them. Read from memory only, with the grant decided
  /// against the roster held: it runs no query.
  public func metricsSnapshot(for principal: String, collectedAt: Double) throws(QueueRejection)
    -> MetricsSnapshot
  {
    try requireMetricsRead(by: principal)
    var snapshot = metrics.snapshot(collectedAt: collectedAt)
    snapshot.nodes = nodeReports()
    return snapshot
  }

  /// A node's newest metrics report as it signed it, for a client to verify against its own roster, if
  /// `principal`'s grants let it read the metrics: `not_found` when none is held. Read from memory only.
  public func nodeMetricsReport(of node: String, for principal: String) throws(QueueRejection) -> Data {
    try requireMetricsRead(by: principal)
    guard let report = nodeMetrics.withLock({ $0.reports[node]?.encoded }) else { throw .notFound }
    return report
  }

  private func requireMetricsRead(by principal: String) throws(QueueRejection) {
    let grants = try readGrants()
    if case .denied(let denial) = decided(
      .metricsRead, grants.holds(.metricsRead, by: principal, evidence: .none, at: now))
    {
      throw .permissionDenied(denial)
    }
  }

  /// The scheduling policy under `roster`, which grants the read and gives the bounds the policy in force is
  /// computed under. Only the queue replaces the roster, so through ``schedulingState(for:)`` `roster` is always
  /// still held; the check in ``refreshPolicy(expected:)`` is defensive, reachable only should the roster be
  /// replaced outside the actor.
  func schedulingState(
    for principal: String, under roster: VerifiedRoster
  ) throws(QueueRejection) -> SchedulingState {
    let grants = GrantEvaluator(roster: roster)
    if case .denied(let denial) = decided(
      .policyRead, grants.holds(.policyRead, by: principal, evidence: .none, at: now))
    {
      throw .permissionDenied(denial)
    }
    try refreshPolicy(expected: roster)
    return try schedulingState(under: roster)
  }

  private func schedulingState(under roster: VerifiedRoster) throws(QueueRejection) -> SchedulingState {
    SchedulingState(
      rosterVersion: roster.rosterVersion, bounds: roster.document.scheduling,
      tuning: try read { try $0.currentTuning() }?.applied, effective: policy)
  }

  /// Recomputes the policy in force when the roster has changed since it was last computed. Each setting that
  /// moves is logged as a policy event with its cause, all in one transaction, then raised as an alert; the
  /// first policy on a database is logged as a baseline, and new bounds that move nothing are logged as
  /// recorded, neither raised. A failure leaves the policy as it was, to be
  /// recomputed by the next request. Returns the roster the policy is in force under, or nil when none is
  /// loaded, and the policy stays as it was.
  ///
  /// - Parameter expected: the roster the policy read was authorized under; refused as `roster_changed`,
  ///   computing nothing, when it is no longer the one held. Counted with no object type: a read has none.
  @discardableResult
  private func refreshPolicy(expected: VerifiedRoster? = nil) throws(QueueRejection) -> VerifiedRoster? {
    guard let roster = gate.roster.current?.roster else { return nil }
    if let expected, expected.contentHash != roster.contentHash {
      throw rosterChanged(nil, checked: expected, current: roster)
    }
    guard roster.contentHash != policyRoster else { return roster }
    let bounds = roster.document.scheduling
    let version = roster.rosterVersion
    let now = self.now
    let (computed, raised) = try write { connection in
      let head = try connection.currentTuning()
      let computed = QueuePolicy.effective(defaults: defaults, bounds: bounds, tuning: head?.settings)
      let after = computed.policy.settings
      var raised: [QueueAlert] = []
      func log(_ reason: PolicyEventReason, _ change: SettingChange? = nil) throws {
        try connection.appendPolicyEvent(
          reason, setting: change.map { ($0.setting, $0.from, $0.to) }, rosterVersion: version,
          tuningHash: head?.applied.contentHash, effective: after, bounds: bounds, at: now)
      }
      if let previous = try connection.lastPolicy() {
        // The tuning is the same on both sides, since applying one logs its own event, so only the defaults
        // and the bounds can have moved a setting; this policy, under the old bounds, separates the two.
        let underOldBounds = QueuePolicy.effective(
          defaults: defaults, bounds: previous.bounds, tuning: head?.settings
        ).policy.settings
        let changes = Self.changes(
          from: previous.effective, to: after, underOldBounds: underOldBounds, tuning: head?.settings,
          defaults: defaults.settings, oldBounds: previous.bounds, bounds: bounds)
        for change in changes {
          try log(PolicyEventReason(change.reason), change)
          raised.append(
            .schedulingSettingChanged(
              reason: change.reason, setting: change.setting, from: change.from, to: change.to,
              rosterVersion: version))
        }
        // Each event records the bounds, so the next recompute compares with the bounds in force.
        if changes.isEmpty, previous.bounds != bounds { try log(.boundsRecorded) }
      } else {
        try log(.baseline)
      }
      if computed.livenessFallback == .engineDefaults {
        raised.append(.livenessThresholdsAtEngineDefaults(rosterVersion: version))
      }
      return (computed.policy, raised)
    }
    inForce.withLock { $0 = computed }
    policyRoster = roster.contentHash
    raised.forEach(alerts)
    return roster
  }

  /// A setting whose value in force moved, with both values as on the wire.
  private struct SettingChange {
    let setting: String
    let from: String
    let to: String
    let reason: SettingMoveReason
  }

  /// Each setting that moved from `before` to `after`, and why: `engine_default_changed` if the defaults alone
  /// give its new value (`underOldBounds`); otherwise the bounds moved it, `tuning_pinned_by_roster` if they no
  /// longer bound it, `bounds_widened` if it is now nearer the value it would have without bounds (the tuned
  /// value, or the default), and `bounds_clamped` if not.
  private static func changes(
    from before: SchedulingSettings, to after: SchedulingSettings, underOldBounds: SchedulingSettings,
    tuning: SchedulingSettings?, defaults: SchedulingSettings, oldBounds: SchedulingBounds?,
    bounds: SchedulingBounds?
  ) -> [SettingChange] {
    func change(
      _ name: String, _ values: (SchedulingSettings) -> [Int64]?, _ wire: ([Int64]?) -> String,
      boundRemoved: Bool
    ) -> SettingChange? {
      guard values(before) != values(after) else { return nil }
      let reason: SettingMoveReason
      if values(after) == values(underOldBounds) {
        reason = .engineDefaultChanged
      } else if boundRemoved {
        reason = .tuningPinnedByRoster
      } else {
        let wanted = tuning.flatMap(values) ?? values(defaults) ?? []
        reason =
          distance(values(after) ?? [], from: wanted) < distance(values(underOldBounds) ?? [], from: wanted)
          ? .boundsWidened : .boundsClamped
      }
      return SettingChange(setting: name, from: wire(values(before)), to: wire(values(after)), reason: reason)
    }
    let single = QueuePolicy.settings.compactMap { setting in
      change(
        setting.wireName, { $0[keyPath: setting.tuned].map { [$0] } }, { wire($0?.first) },
        boundRemoved: oldBounds?[keyPath: setting.bound] != nil && bounds?[keyPath: setting.bound] == nil)
    }
    let retry = change(
      QueuePolicy.retryBackoffWireName, \.retryBackoffSeconds, wire,
      boundRemoved: oldBounds?.retryBackoffSeconds != nil && bounds?.retryBackoffSeconds == nil)
    return single + (retry.map { [$0] } ?? [])
  }

  /// How far `values` is from `target`: first in the number of values (retry steps), then in their sum of
  /// differences.
  private static func distance(_ values: [Int64], from target: [Int64]) -> (Int, Int64) {
    (abs(values.count - target.count), zip(values, target).reduce(0) { $0 + abs($1.0 - $1.1) })
  }

  private static func wire(_ value: Int64?) -> String { value.map(String.init) ?? "null" }

  private static func wire(_ steps: [Int64]?) -> String {
    steps.map { "[" + $0.map(String.init).joined(separator: ",") + "]" } ?? "null"
  }

  // MARK: Reads

  /// One of `principal`'s jobs, if its grants let it read the job. Another submitter's job is reported as not
  /// found.
  public func job(_ jobID: String, for principal: String) throws(QueueRejection) -> JobRecord {
    let grants = try readGrants()
    let now = self.now
    return try read { connection in
      guard let job = try connection.job(try ownJobID(jobID)), job.submitter == principal else {
        throw QueueRejection.notFound
      }
      if case .denied(let denial) = decided(
        .jobsStatusRead,
        grants.evaluate(
          .jobsStatusRead, by: principal, attributes: Self.readAttributes(of: job), evidence: .none, at: now))
      {
        throw QueueRejection.permissionDenied(denial)
      }
      return try record(job, in: connection)
    }
  }

  public static let maximumPageSize = 100

  /// `principal`'s jobs in submission order, one page at a time, without those its grants do not let it read.
  /// A page can hold fewer jobs than `limit` while more follow: the cursor follows the last job scanned.
  public func jobs(
    for principal: String, state: JobState?, band: Band?, limit: Int, cursor: String?
  ) throws(QueueRejection) -> JobPage {
    guard (1...Self.maximumPageSize).contains(limit) else {
      throw .invalidQuery("limit must be 1 to \(Self.maximumPageSize)")
    }
    let position = try cursor.map(Self.position(of:)) ?? (submittedAt: Int64.min, jobID: Data())
    let grants = try readGrants()
    let now = self.now
    if case .denied(let denial) = decided(
      .jobsStatusRead, grants.holds(.jobsStatusRead, by: principal, evidence: .none, at: now))
    {
      throw .permissionDenied(denial)
    }
    return try read { connection in
      let rows = try connection.jobs(
        submitter: principal, state: state, band: band, after: position, limit: limit + 1)
      let scanned = Array(rows.prefix(limit))
      let readable = scanned.filter { job in
        grants.evaluate(
          .jobsStatusRead, by: principal, attributes: Self.readAttributes(of: job), evidence: .none, at: now)
          == .allowed
      }
      let next = rows.count > limit ? scanned.last.map { "\($0.submittedAt):\($0.id.lowercaseHex)" } : nil
      return JobPage(jobs: try readable.map { try record($0, in: connection) }, nextCursor: next)
    }
  }

  private static func position(of cursor: String) throws(QueueRejection) -> (submittedAt: Int64, jobID: Data)
  {
    let parts = cursor.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, let submittedAt = Int64(parts[0]),
      let jobID = Data(lowercaseHex: String(parts[1]), count: 32)
    else { throw .invalidQuery("invalid cursor") }
    return (submittedAt, jobID)
  }

  // MARK: Grants

  /// Refuses a request checked under a roster other than the one held now. Its signers' standing and grants
  /// were judged under the roster it was checked against, outside the actor, and everything else is judged
  /// under the one held now, so the two must be the same roster. Called in each request's actor turn before its
  /// replay record is written, with no suspension between, so a roster adopted after the check refuses the
  /// request unrecorded; sent again, it is checked under the roster held then.
  func requireCheckedUnderCurrentRoster<Body>(
    _ request: CheckedRequest<Body>
  ) throws(QueueRejection) {
    try requireUnchanged(request.trust.roster, objectType: request.object.header.objectType)
  }

  /// ``requireCheckedUnderCurrentRoster(_:)`` for a request of `objectType` checked under `checked`.
  func requireUnchanged(_ checked: VerifiedRoster, objectType: ObjectType) throws(QueueRejection) {
    guard let current = gate.roster.current?.roster else { throw .rosterUnavailable }
    guard checked.contentHash != current.contentHash else { return }
    throw rosterChanged(objectType, checked: checked, current: current)
  }

  /// Counts a `roster_changed` refusal of a request of `objectType`, nil for an unsigned read.
  private func rosterChanged(
    _ objectType: ObjectType?, checked: VerifiedRoster, current: VerifiedRoster
  ) -> QueueRejection {
    metrics.increment(
      MetricCatalog.queueRosterChangedTotal, labels: [LabelValue(ObjectTypeLabel(objectType))])
    return .rosterChanged(checked: checked.rosterVersion, current: current.rosterVersion)
  }

  /// The requester's grants for `permission` (docs/spec/grants.md), under the roster its request was checked
  /// against, with what its signatures prove. A repeat was checked again in full, so it proves as much as the
  /// first copy.
  ///
  /// - Parameter attributes: nil when the request names nothing to scope by; the requester need only hold the
  ///   permission.
  private func decision<Body>(
    _ permission: Permission, _ request: CheckedRequest<Body>, attributes: RequestAttributes?
  ) -> AuthorizationDecision {
    let grants = GrantEvaluator(roster: request.trust.roster)
    guard let attributes else {
      return decided(
        permission, grants.holds(permission, by: request.signer.id, evidence: request.evidence, at: now))
    }
    return decided(
      permission,
      grants.evaluate(
        permission, by: request.signer.id, attributes: attributes, evidence: request.evidence, at: now))
  }

  func authorize<Body>(
    _ permission: Permission, _ request: CheckedRequest<Body>, attributes: RequestAttributes?
  ) throws(QueueRejection) {
    if case .denied(let denial) = decision(permission, request, attributes: attributes) {
      throw .permissionDenied(denial)
    }
  }

  /// Counts a grant decision, as `authz_decisions_total` with this verifier `coordinator`.
  /// Inside a transaction, an allowed decision is counted once it commits; a denial is the answer given, and is
  /// counted whether or not the transaction is.
  private func decided(
    _ permission: Permission, _ decision: AuthorizationDecision
  ) -> AuthorizationDecision {
    guard let labels = decision.labels(for: permission) else { return decision }
    if writing {
      uncommitted.append(.decision(labels: labels, denied: decision != .allowed))
    } else {
      metrics.increment(MetricCatalog.authzDecisionsTotal, labels: labels)
    }
    return decision
  }

  /// Reads are not signed; they are evaluated against the current roster, with no presence.
  private func readGrants() throws(QueueRejection) -> GrantEvaluator {
    guard let roster = gate.roster.current?.roster else { throw .rosterUnavailable }
    return GrantEvaluator(roster: roster)
  }

  /// Running a job on a node: its class, and where it lands, which is the node's roster labels.
  static func runAttributes(of job: JobRow, labels: Set<String>) -> RequestAttributes {
    RequestAttributes(jobClass: job.schedule.jobClass, nodeLabels: labels)
  }

  /// Reads are answered only for the principal's own jobs.
  private static func readAttributes(of job: JobRow) -> RequestAttributes {
    RequestAttributes(jobClass: job.schedule.jobClass, own: true)
  }

  // MARK: Helpers

  private func ownJobID(_ jobID: String) throws(QueueRejection) -> Data {
    guard let id = Data(lowercaseHex: jobID, count: 32) else { throw .notFound }
    return id
  }

  private func ownJob(_ jobID: String, submitter: String) throws(QueueRejection) -> JobRow {
    let id = try ownJobID(jobID)
    return try read { connection in
      guard let job = try connection.job(id), job.submitter == submitter else {
        throw QueueRejection.notFound
      }
      return job
    }
  }

  /// Records `request` against replay and makes `change`, in one transaction, logging an acceptance under
  /// the development key. Nil when a copy of the object was recorded first.
  func accept<Body, T: Sendable>(
    _ request: CheckedRequest<Body>, _ change: (Connection, VerifiedObject) throws -> T
  ) throws(QueueRejection) -> T? {
    let now = self.now
    return try write { connection -> T? in
      guard let verified = try request.commit(in: connection) else { return nil }
      if verified.acceptedUnderDevelopmentKey {
        try connection.recordDevelopmentKeyAcceptance(
          signer: request.signer.id, uniqueID: request.object.header.uniqueID.bytes,
          objectType: request.object.header.objectType, at: now)
      }
      return try change(connection, verified)
    }
  }

  /// Applies `event` through the state machine and logs it. An event that does not apply means the stored
  /// state contradicts the caller's checks: the transaction is rolled back.
  private func applyExpected(
    _ event: QueueEvent, to job: inout JobRow, attempt: Int64?, node: String?, at now: Int64,
    in connection: Connection
  ) throws {
    let retry: RetryDecision
    if job.infrastructureRetries >= policy.maximumInfrastructureRetries {
      retry = .exhausted
    } else {
      retry =
        now + policy.retryBackoff[Int(job.infrastructureRetries)] <= job.expiresAt ? .allowed : .expiresFirst
    }
    guard
      let next = transition(from: job.state, on: event, retrySafety: job.schedule.retrySafety, retry: retry)
    else { throw CorruptRow() }
    let from = job.state
    if next.countsAsRetry {
      job.notBefore = now + policy.retryBackoff[Int(job.infrastructureRetries)]
      job.infrastructureRetries += 1
    }
    job.state = next.to
    job.stateReason = next.reason
    try connection.updateJob(job)
    try connection.appendEvent(
      job: job.id, at: now, from: from, to: next.to, attempt: attempt, node: node, reason: next.reason)
    uncommitted.append(.transition(to: next.to, reason: next.reason))
  }

  private func end(
    _ attempt: inout AttemptRow, as state: AttemptState, reason: TransitionReason, at now: Int64,
    result: Data? = nil, in connection: Connection
  ) throws {
    attempt.state = state
    attempt.endedAt = now
    attempt.endReason = reason
    attempt.resultObject = result
    try connection.updateAttempt(attempt)
    countEnd(of: attempt, as: state, reason: reason)
  }

  private func record(_ job: JobRow, in connection: Connection) throws -> JobRecord {
    let attempts = try connection.attempts(of: job.id)
    // Asked only of a job with a running attempt, as few are: no other answer has a `settles_by`.
    let settlements =
      attempts.contains { $0.state == .running }
      ? try connection.settlementTimes(
        of: job.id, grace: policy.runtimeGrace, sweepInterval: policy.sweepInterval) : [:]
    let schedule = job.schedule
    return JobRecord(
      jobID: job.id.lowercaseHex, state: job.state, stateReason: job.stateReason, submitter: job.submitter,
      jobClass: schedule.jobClass, band: schedule.band, nodeLabels: schedule.nodeLabels,
      resources: schedule.resources, retrySafety: schedule.retrySafety,
      maxRuntimeSeconds: schedule.maxRuntimeSeconds, issuedAt: job.issuedAt, expiresAt: job.expiresAt,
      submittedAt: job.submittedAt, notBefore: job.notBefore,
      infrastructureRetries: job.infrastructureRetries,
      attempts: attempts.map {
        AttemptRecord(
          number: $0.number, nodeID: $0.nodeID, state: $0.state, offeredAt: $0.offeredAt,
          offerExpiresAt: $0.offerExpiresAt, startedAt: $0.startedAt, endedAt: $0.endedAt,
          endReason: $0.endReason, settlesBy: settlements[$0.number])
      },
      history: try connection.events(of: job.id),
      resultObject: attempts.last { $0.resultObject != nil }?.resultObject)
  }

  /// Database work in one transaction. Queue refusals pass through and roll it back; any other failure is
  /// reported as `store_unavailable`.
  func write<T: Sendable>(_ body: (Connection) throws -> T) throws(QueueRejection) -> T {
    writing = true
    defer { writing = false }
    do throws(QueueRejection) {
      let result = try read { connection in try connection.transaction { try body(connection) } }
      countCommitted()
      return result
    } catch {
      countDenials()
      throw error
    }
  }

  func read<T: Sendable>(_ body: (Connection) throws -> T) throws(QueueRejection) -> T {
    do {
      return try database.withConnection(body)
    } catch let rejection as QueueRejection {
      throw rejection
    } catch {
      storeErrors.report(error)
      throw .storeUnavailable
    }
  }
}

extension UUID {
  /// The 16 bytes in RFC 9562 order.
  var bytes: Data { withUnsafeBytes(of: uuid) { Data($0) } }
}

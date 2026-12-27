import CerebryteCore
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteScrape
import CerebryteSessionClient
import CerebryteStorage
import Foundation
import Logging

/// What the worker runs with.
public struct WorkerEnvironment: Sendable {
  public let identity: NodeIdentity
  public let trust: FleetTrust
  /// `worker.sqlite`.
  public let database: Database
  /// Where the private prekeys are kept.
  public let prekeyFiles: PrekeyFiles
  /// Where `cerebryte-worker clock-reset` leaves a reset for the worker.
  public let clockResetHandoff: ClockResetHandoff
  /// The allocatable capacity detected at start.
  public let capacity: Capacity
  /// The worker's own metrics, served by its scrape listener.
  public let metrics: MetricRegistry
  public let transport: any CoordinatorTransport
  public let executor: any TaskExecutor
  /// The host's memory pressure and swap, watched while attempts run.
  public let memory: any MemoryWatch
  /// Its guarded time judges every object, roster staleness and all time-driven work; its raw clock is what the
  /// worker signs with (docs/spec/time.md, "Two clocks").
  public let clockGuard: ClockGuard
  /// For the heartbeat cadence and back-off: never the wall clock, which can step.
  public let clock: any Clock<Duration>
  public let alertThresholds: WorkerAlertThresholds
  public let limits: WorkerLimits
  public let alerts: @Sendable (WorkerAlert) -> Void
  public let logger: Logger
  /// A value in 0..<1, for back-off jitter.
  public let random: @Sendable () -> Double

  public init(
    identity: NodeIdentity, trust: FleetTrust, database: Database, prekeyFiles: PrekeyFiles,
    clockResetHandoff: ClockResetHandoff, capacity: Capacity, metrics: MetricRegistry,
    transport: any CoordinatorTransport, executor: any TaskExecutor, memory: any MemoryWatch,
    clockGuard: ClockGuard,
    clock: any Clock<Duration>, alertThresholds: WorkerAlertThresholds = .standard,
    limits: WorkerLimits = .standard, alerts: @escaping @Sendable (WorkerAlert) -> Void, logger: Logger,
    random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
  ) {
    self.identity = identity
    self.trust = trust
    self.database = database
    self.prekeyFiles = prekeyFiles
    self.clockResetHandoff = clockResetHandoff
    self.capacity = capacity
    self.metrics = metrics
    self.transport = transport
    self.executor = executor
    self.memory = memory
    self.clockGuard = clockGuard
    self.clock = clock
    self.alertThresholds = alertThresholds
    self.limits = limits
    self.alerts = alerts
    self.logger = logger
    self.random = random
  }
}

/// The worker: heartbeats, claims, and the attempts it runs (docs/spec/worker.md). Everything it acts on is
/// checked against the roster it holds; the coordinator is trusted only to relay.
public actor WorkerEngine {
  let environment: WorkerEnvironment
  nonisolated let metrics: MetricRegistry
  let requestSigner: RequestSigner
  private var roster: WorkerRoster
  /// The longest wait a claim may ask for, from the last heartbeat reply; nil before the first, when no claim may
  /// be sent (`heartbeat_required`).
  private var maximumClaimWait: Int64?
  /// The attempts running in this process.
  var executions: [AttemptReference: Task<Void, Never>] = [:]
  /// Why a run in this process is being stopped.
  var stopRequests: [AttemptReference: StopRequest] = [:]
  /// Attempts told started before a restart, never run, that run once a heartbeat reply confirms them.
  var awaitingConfirmation: Set<AttemptReference> = []
  /// The results the previous process left unanswered, counted as recovered once the coordinator answers each.
  var recoveredResults: Set<AttemptReference> = []
  /// Why the last send of each result waiting did not settle; its next send is counted as a retry under it.
  var unsettledResults: [AttemptReference: Reason] = [:]
  /// The run of metrics reports the last belonged to; nil before the first.
  var reportRun: MetricsReportRun?
  /// Why reports were refused since one was last taken, each logged once.
  var reportRefusals: Set<String> = []
  /// Whether a report has had to leave samples out.
  var reportTrimmed = false
  /// The cancels not obeyed, by attempt, while the attempt lasts.
  var cancelRefusals: [AttemptReference: CancelRefusals] = [:]
  var deliveryTask: Task<Void, Never>?
  var deliveryRequested = false
  /// The worker's monotonic clock, for outages and alert intervals.
  let uptime: Uptime
  /// When a heartbeat was last accepted or refused for the node's standing, or the engine made, in uptime: the
  /// start of any outage.
  private var lastAnsweredAt: Int64 = 0
  private var unreachableRaised = false
  /// Whether the last heartbeat was held back with the roster past the bound: no session opens past it once the
  /// directory has answered with none fresher, which says nothing of whether the coordinator can be reached.
  private var heartbeatWithheld = false
  /// When the directory was last asked for a fresh roster while the one held was past the bound, in uptime, and how
  /// the asking failed.
  private var staleCatchUp: (at: Int64, failure: ClientFailure)?
  /// Why the coordinator last refused a heartbeat for the node's standing, until it accepts one: while set, the
  /// worker claims nothing.
  private(set) var standingRefusal: String?
  /// Whether the last claim answered was refused `signed_before_reset`, logged once until a claim is answered
  /// otherwise: a node whose clock ran ahead with the coordinator's is refused so at every claim until its clock
  /// passes its floor (docs/spec/time.md, "Claims and heartbeats signed before a reset").
  private var claimSignedBeforeReset = false
  /// When repeated fencing was last raised, in uptime.
  var fencingRaisedAt: Int64?
  private var clockSkewRaised = false
  /// Whether a prekey publication refused for its time raised `clock_skew_suspected`, until one is accepted.
  private var publicationClockSkewRaised = false
  /// The private prekeys held, by prekey id.
  var prekeys: [UUID: WorkerPrekey]
  /// The prekey the coordinator last said it holds for this node.
  var coordinatorPrekeyID: UUID?
  var publicationTask: Task<Void, Never>?
  var publicationRequested = false
  /// The prekey whose publication the event log last recorded since the worker started.
  var recordedPublication: UUID?
  /// The last prekey the coordinator refused definitively, not sent again under the same roster.
  var refusedPublication: PrekeyRefusal?
  /// A publication refused for its time window waits until the coordinator takes a request's time again.
  var publicationAwaitsClocks = false
  /// The prekey ids, unknown to the worker, that the coordinator named and the worker made a new prekey for, oldest
  /// first, and when in uptime it last did.
  var strangersReplaced: [UUID] = []
  var strangerReplacedAt: Int64?
  /// When, in uptime, `prekey_churn` was last raised.
  var prekeyChurnRaisedAt: Int64?
  /// Since when, in uptime, the coordinator has held no valid prekey of this node; nil while it holds one.
  var unpublishedSince: Int64? = 0
  var unpublishedRaised = false
  /// What the clock events written so far have logged and raised.
  private var clockReport: ClockReport
  /// The clock's offset from the coordinator's, measured from heartbeat exchanges, in memory only.
  var clockOffset: WorkerClockOffset
  /// Whether an estimate since the worker started has been certainly within its refuse limit: until then it
  /// claims nothing (docs/spec/time.md, "Limits").
  var clockOffsetMeasured = false
  var clockUnmeasuredLogged = false
  /// The node's clock standing the coordinator last reported; nil before one.
  var reportedClockStanding: ClockStanding?
  /// The resets refused lately, by content hash, or exact bytes for one that does not parse.
  var refusedResets = RecentContentHashes(capacity: WorkerEngine.refusedResetsRemembered)
  /// Whether a reset handed over could not be read, logged once until one is taken up.
  var handoffUnreadable = false
  /// The reset handed over that is kept for a refusal that passes by itself, and that refusal, logged once while
  /// it waits.
  var keptHandoff: KeptHandoff?

  /// How often the worker checks its roster's staleness and its link to the coordinator, whatever its
  /// heartbeats are doing.
  static let watchInterval: Int64 = JobObjects.heartbeatInterval
  /// Refusals for a request's time window: with the clock tolerance, a sign of clocks out of step (cerebryte#23).
  static let clockSkewReasons: Set<String> = ["expired", "not_yet_valid"]

  /// Loads the stored roster chain and the prekeys held; a chain that fails re-verification, or a prekey file that
  /// cannot be read, stops the worker from starting.
  public init(_ environment: WorkerEnvironment) throws(WorkerStartupError) {
    self.environment = environment
    metrics = environment.metrics
    requestSigner = RequestSigner(
      identity: environment.identity, fleetID: environment.trust.fleetID, signingBy: environment.clockGuard)
    let guarded = environment.clockGuard.clock
    roster = WorkerRoster(
      store: RosterStore(database: environment.database, trust: environment.trust, clock: guarded),
      identity: environment.identity, replayStore: SQLiteReplayStore(database: environment.database),
      clock: guarded, alerts: environment.alerts, logger: environment.logger)
    uptime = Uptime(environment.clock)
    clockOffset = WorkerClockOffset(
      window: environment.limits.clockOffsetWindow, tolerance: environment.limits.clockOffsetTolerance)
    do {
      prekeys = Dictionary(
        uniqueKeysWithValues: try environment.prekeyFiles.load(nodeID: environment.identity.nodeID).map {
          ($0.id, $0)
        })
    } catch {
      throw .prekeys(error)
    }
    environment.clockResetHandoff.removeLeftovers(
      writtenBy: environment.clockGuard.rawClock.now().addingTimeInterval(-ClockResetHandoff.leftoverAge))
    do {
      try roster.load()
    } catch {
      throw .rosterLoad(error)
    }
    // The start's clock event and a mark with the boot clock beside it are written at once.
    var report = ClockReport(settings: environment.clockGuard.settings)
    do {
      let events = try environment.clockGuard.checkpoint()
      Self.record(events, in: &report, environment)
      environment.metrics.countClockEvents(events)
    } catch {
      environment.logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
    }
    clockReport = report
    metrics.exportClock(environment.clockGuard.status)
    Self.recordClockReads(report, environment)
    metrics.set(MetricCatalog.clockOffsetMeasured, to: 0)
    gaugeCapacity()
    environment.transport.serve(self)
  }

  /// Heartbeats every 15 s, and claims, admits and starts work while the worker may, until canceled. Refuses to
  /// start when what the last process left cannot be settled.
  ///
  /// - Parameters:
  ///   - scrape: the scrape listener, run beside the engine over its metrics. It binds first, before the worker
  ///     settles what the last process left or sends anything, and a listener that fails, such as one that cannot
  ///     bind its address, stops the worker. Its settings not at their defaults are logged as
  ///     `worker_setting_changed`. `onScrapeListening` is called with its port once it listens.
  public func run(
    scrape: ScrapeListener.Configuration? = nil,
    onScrapeListening: @escaping @Sendable (Int?) async -> Void = { _ in }
  ) async throws(WorkerStartError) {
    let (listening, signal) = AsyncStream<Void>.makeStream()
    let listener: (@Sendable () async throws -> Void)?
    do {
      listener = try scrape.map { configuration in
        try scrapeListener(configuration) { port in
          await onScrapeListening(port)
          signal.yield()
        }
      }
    } catch {
      throw .scrapeListenerFailed(error)
    }
    warnOfChangedSettings(scrape: scrape?.settings)
    do {
      try await withThrowingDiscardingTaskGroup { group in
        if let listener {
          group.addTask {
            defer { signal.finish() }
            do {
              try await listener()
            } catch  where Task.isCancelled {
              return
            }
          }
          // A listener that ends before it listens has failed, or was canceled: either way the worker stops.
          guard await Self.signaled(listening) else { return }
        }
        try await self.recoverAtStart()
        // The listener may have failed meanwhile: then no loop starts.
        guard !group.isCancelled else { return }
        group.addTask { await self.heartbeatLoop() }
        group.addTask { await self.claimLoop() }
        group.addTask { await self.watchLoop() }
        group.addTask { await self.watchMemoryPressure() }
        group.addTask { await self.reportLoop() }
      }
    } catch let error as WorkerStartError {
      shutdown()
      throw error
    } catch is CancellationError {
      shutdown()
      return
    } catch {
      shutdown()
      environment.logger.error("metrics_listener_failed", metadata: ["error": "\(error)"])
      throw .scrapeListenerFailed(error)
    }
    shutdown()
  }

  /// Whether `stream` yields before it finishes.
  private static func signaled(_ stream: AsyncStream<Void>) async -> Bool {
    for await _ in stream { return true }
    return false
  }

  /// Settles what the last process left, trying a transient failure again; a failure that is not is logged as
  /// `worker_recovery_failed` and refuses the start.
  private func recoverAtStart() async throws {
    do {
      try await Self.retryingTransient(on: environment.clock, random: environment.random) {
        try self.recover()
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Whatever recovery started, such as delivering a result it settled, stops with the worker.
      environment.logger.error("worker_recovery_failed", metadata: ["error": "\(error)"])
      throw WorkerStartError.recoveryFailed(error)
    }
  }

  /// Descriptors the worker holds back beside those open at its start and its scrape listener's socket and
  /// connections, for its databases and the files it reads: fixed, not a setting. Not sized for its client's
  /// connections to the coordinator or for what a job's task opens (docs/operations.md, "Connection limits").
  static let descriptorsReserved: Int64 = 64

  /// Refuses a scrape listener with `settings` when its socket, its connection limit with its burst, and the
  /// ``descriptorsReserved``, together with the descriptors `usage` has open, could need more than its limit. `run`
  /// checks before it makes or opens anything in its state directory, so a refused start changes nothing there.
  public static func checkDescriptors(
    scrape settings: ScrapeSettings, in usage: DescriptorBudget.Usage
  ) throws(DescriptorBudget.Exceeded) {
    try DescriptorBudget.check(
      [settings.connectionLimit], reserved: descriptorsReserved, reserveSetting: nil, in: usage)
  }

  /// The scrape listener over the worker's metrics, labeled with its node id, ready to run.
  private func scrapeListener(
    _ configuration: ScrapeListener.Configuration, onListening: @escaping @Sendable (Int?) async -> Void
  ) throws -> @Sendable () async throws -> Void {
    let application = try ScrapeListener.makeApplication(
      configuration: configuration, metrics: metrics,
      snapshot: { [self] in labeledSnapshot(collectedAt: $0) }, clock: environment.clockGuard.rawClock,
      uptime: environment.clock, logger: environment.logger, onServerRunning: onListening)
    return { try await application.run() }
  }

  /// Warns of each limit, alert threshold, clock guard setting and scrape setting not at its default, so a change to
  /// one is seen in the log.
  private func warnOfChangedSettings(scrape: ScrapeSettings?) {
    let settings = environment.alertThresholds.settings + environment.limits.settings
    let defaults = WorkerAlertThresholds.standard.settings + WorkerLimits.standard.settings
    var changed = zip(settings, defaults).map { (name: $0.name, value: $0.value, standard: $1.value) }
    changed.append(contentsOf: environment.clockGuard.settings.values)
    changed.append(contentsOf: scrape?.values ?? [])
    for setting in changed where setting.value != setting.standard {
      environment.logger.warning(
        "worker_setting_changed",
        metadata: [
          "setting": "\(setting.name)", "value": "\(setting.value)", "default": "\(setting.standard)",
        ])
    }
  }

  /// How many times recovery is tried when the store is contended.
  static let recoveryAttempts = 3

  /// Runs `body`, trying again after a back-off while the store reports contention, up to `recoveryAttempts`
  /// times in all; any other error, or contention that lasts, is thrown.
  static func retryingTransient(
    isolation: isolated (any Actor)? = #isolation, on clock: any Clock<Duration>, random: () -> Double,
    _ body: () async throws -> Void
  ) async throws {
    var backoff = Backoff()
    for attempt in 1...recoveryAttempts {
      do {
        return try await body()
      } catch  where attempt < recoveryAttempts && isContention(error) {
        try await clock.sleep(for: backoff.next(retryAfterSeconds: nil, random: random))
      }
    }
  }

  /// SQLite's busy and locked results, both reported as busy: recovery runs on an open database, so the errors
  /// of opening one cannot arise.
  private static func isContention(_ error: any Error) -> Bool {
    (error as? SQLiteError)?.kind == .busy
  }

  /// Stops the runs in this process unrecorded, as a crash would: they are recovered at the next start. The clock
  /// mark is written whatever its interval.
  func shutdown() {
    for execution in executions.values { execution.cancel() }
    deliveryTask?.cancel()
    publicationTask?.cancel()
    writeClockMark { try environment.clockGuard.flush() }
  }

  /// Writes the clock mark and its pending events: when due at a watch, every heartbeat interval, and whatever the
  /// interval at shutdown. A write that fails is logged and tried again at the next watch: the events wait, and
  /// the mark only lags.
  private func writeClockMark(_ write: () throws -> [ClockEvent]) {
    do {
      recordClockEvents(try write())
    } catch {
      environment.logger.error("clock_mark_write_failed", metadata: ["error": "\(error)"])
      metrics.exportClock(environment.clockGuard.status)
    }
    Self.recordClockReads(clockReport, environment)
  }

  /// Counts and logs what the guard's readings met since the last write, whether or not the write succeeded.
  private static func recordClockReads(_ report: ClockReport, _ environment: WorkerEnvironment) {
    let reads = environment.clockGuard.takeReads()
    environment.metrics.countClockReads(reads)
    if let line = report.report(reads) {
      environment.logger.warning("\(line.token)", metadata: line.metadata.mapValues { .string($0) })
    }
  }

  /// Logs, counts and raises the clock events just written, and gauges the guard.
  func recordClockEvents(_ events: [ClockEvent]) {
    restartClockMeasure(after: events)
    Self.record(events, in: &clockReport, environment)
    metrics.countClockEvents(events)
    metrics.exportClock(environment.clockGuard.status)
  }

  /// Logs the clock events just written, oldest first, and raises their alerts.
  private static func record(
    _ events: [ClockEvent], in report: inout ClockReport, _ environment: WorkerEnvironment
  ) {
    let (lines, alerts) = report.report(events, at: environment.clockGuard.elapsed)
    for line in lines {
      let metadata = line.metadata.mapValues { Logger.MetadataValue.string($0) }
      if line.isWarning {
        environment.logger.warning("\(line.token)", metadata: metadata)
      } else {
        environment.logger.info("\(line.token)", metadata: metadata)
      }
    }
    for alert in alerts {
      switch alert {
      case .clockBehind(let behindSeconds, let highWater):
        environment.alerts(.clockBehind(behindSeconds: behindSeconds, highWater: highWater))
      case .clockSteppedForward(let stepSeconds, let settleSeconds):
        environment.alerts(.clockSteppedForward(stepSeconds: stepSeconds, settleSeconds: settleSeconds))
      }
    }
  }

  /// Settles what the worker's last process left: an attempt never asked to start is dropped, and one asked to start
  /// waits for the next heartbeat's reply. One told started that never began runs, but only once a reply says it is
  /// still the node's with no stop for it, since it may have been stopped or reassigned meanwhile, and only while its
  /// spec is fresh: past its expiry it is refused instead. One that began executing may have run in part, so it is
  /// reported as an infrastructure failure and never run again. A cancel obeyed before the restart stays obeyed: its
  /// attempt reports `canceled`. Results not yet answered are delivered.
  ///
  /// Each is counted in `worker_restart_recoveries_total` by its kind as it is settled: a start once a reply
  /// confirms it, a result once the coordinator answers it.
  func recover() throws {
    recoveredResults = Set(
      try environment.database.withConnection { try $0.pendingResults() }.map(\.reference))
    for attempt in try environment.database.withConnection({ try $0.liveAttempts() })
    where executions[attempt.reference] == nil {
      switch (attempt.phase, attempt.cancelHash) {
      case (.admitted, _):
        if try transition(attempt.reference, from: .admitted, to: .dropped, (.dropped, "worker_restarted")) {
          countRecovery(.droppedAttempt)
        }
      case (.toldStarted, .some), (.executing, .some):
        try finish(attempt.reference, from: attempt.phase, .canceled, exitCode: nil, reason: nil)
        countRecovery(.canceledRun)
      case (.toldStarted, .none):
        awaitingConfirmation.insert(attempt.reference)
      case (.executing, .none):
        try finish(attempt.reference, .infrastructureFailure, exitCode: nil, reason: "worker_restarted")
        countRecovery(.interruptedRun)
      default:
        break
      }
    }
    scheduleDelivery()
  }

  private func heartbeatLoop() async {
    while !Task.isCancelled {
      do {
        try await heartbeat()
        try await environment.clock.sleep(for: .seconds(JobObjects.heartbeatInterval))
      } catch is CancellationError {
        return
      } catch {
        await pause(after: error)
      }
    }
  }

  /// Claims again at once after an empty wait that really waited or an admitted offer, and after a back-off once
  /// an offer is not admitted or an empty answer comes much sooner than the wait asked for, so a coordinator cannot
  /// drive the worker in a loop of signed claims; otherwise waits a heartbeat interval, for the roster or room to
  /// change, renewing its claim session first when that is close to its maximum age.
  private func claimLoop() async {
    var backoff = Backoff()
    while !Task.isCancelled {
      do {
        let asked = Duration.seconds(claimWait)
        let (outcome, took) = try await Self.timed(on: environment.clock) { try await self.claim() }
        switch outcome {
        case .offer(let offer):
          guard try await admit(offer) == .admitted else {
            try await environment.clock.sleep(
              for: backoff.next(retryAfterSeconds: nil, random: environment.random))
            continue
          }
          backoff = Backoff()
          _ = try await start(offer.reference)
        case .noOffer:
          guard took < max(asked / 2, Self.shortestClaimAnswer) else {
            backoff = Backoff()
            continue
          }
          try await environment.clock.sleep(
            for: backoff.next(retryAfterSeconds: nil, random: environment.random))
        case .refused, .notClaiming:
          // No claim waits in the claim session now, so renewing it cuts none; and it runs here, not among the
          // heartbeats, whose turn a handshake on the claim session's longer timeouts must never hold up.
          await environment.transport.renewClaimSession()
          try await environment.clock.sleep(for: .seconds(JobObjects.heartbeatInterval))
        }
      } catch is CancellationError {
        return
      } catch {
        await pause(after: error)
      }
    }
  }

  /// An empty answer sooner than this, or than half the wait asked for, did not wait.
  static let shortestClaimAnswer: Duration = .seconds(1)

  /// What `body` returned, and how long it took on `clock`.
  private static func timed<C: Clock<Duration>>(
    isolation: isolated (any Actor)? = #isolation, on clock: C, _ body: () async throws -> ClaimOutcome
  ) async throws -> (ClaimOutcome, Duration) {
    let start = clock.now
    let outcome = try await body()
    return (outcome, start.duration(to: clock.now))
  }

  /// Watches on its own timer, so a worker whose heartbeats hang or go unanswered still raises what it must.
  private func watchLoop() async {
    while !Task.isCancelled {
      watch()
      do {
        try await environment.clock.sleep(for: .seconds(Self.watchInterval))
      } catch {
        return
      }
    }
  }

  /// Logs and counts each memory-pressure event the host signals while attempts run, until canceled.
  func watchMemoryPressure() async {
    for await level in environment.memory.pressureEvents() where isRunningAttempts {
      countMemoryPressure(level)
      environment.logger.warning("memory_pressure", metadata: ["level": "\(level.rawValue)"])
    }
  }

  /// Reads the swap in use while attempts run, and logs it when any is.
  private func readSwap() {
    guard isRunningAttempts, let used = environment.memory.swapUsedBytes() else { return }
    metrics.set(MetricCatalog.workerSwapUsedBytes, to: Double(used))
    guard used > 0 else { return }
    environment.logger.info("swap_in_use", metadata: ["bytes": "\(used)"])
  }

  /// Whether any attempt is running in this process.
  var isRunningAttempts: Bool { !executions.isEmpty }

  /// Raises each roster staleness bound newly crossed, applies the roster held to the attempts not yet ended,
  /// prunes results answered long enough ago, and raises an outage once no heartbeat has been accepted for longer
  /// than the configured threshold.
  func watch() {
    // The estimate ages between answers, and an outage brings none.
    feedClockAgreement(at: environment.clockGuard.elapsed)
    writeClockMark { try environment.clockGuard.checkpoint() }
    takeHandedOverReset()
    carryOutClockQuarantine()
    roster.raiseStaleness(at: now)
    // Entries expire while the coordinator is out of reach too.
    do {
      try enforceStanding()
    } catch {
      environment.logger.error("standing_not_applied", metadata: ["error": "\(error)"])
    }
    pruneAnsweredResults()
    do {
      try deleteLapsedPrekeys()
    } catch {
      environment.logger.error("prekey_deletion_failed", metadata: ["error": "\(error)"])
    }
    watchPrekeyPublication()
    gaugeOutbox()
    let unanswered = uptime.seconds - lastAnsweredAt
    metrics.set(MetricCatalog.workerCoordinatorUnansweredSeconds, to: Double(unanswered))
    // A node its roster takes out of service expects its heartbeats refused, and one whose roster is past the bound
    // holds them back.
    guard unanswered > environment.alertThresholds.coordinatorUnreachableAfterSeconds, !unreachableRaised,
      !standing.isOutOfService, !heartbeatWithheld
    else {
      return
    }
    unreachableRaised = true
    environment.alerts(.coordinatorUnreachable(unansweredSeconds: unanswered))
  }

  /// Drops results the coordinator answered longer than the configured retention ago: the event log keeps the
  /// record, and a result still waiting is never dropped.
  private func pruneAnsweredResults() {
    let before = now - environment.limits.answeredResultRetentionSeconds
    do {
      try environment.database.withConnection { try $0.pruneAnswered(before: before) }
    } catch {
      environment.logger.error("outbox_prune_failed", metadata: ["error": "\(error)"])
    }
  }

  /// Notes a heartbeat the coordinator accepted, ending any outage raised and any standing refusal.
  private func heartbeatAnswered() {
    if let reason = standingRefusal {
      standingRefusal = nil
      environment.logger.info("standing_restored", metadata: ["reason": "\(reason)"])
    }
    coordinatorAnswered()
  }

  /// Notes a heartbeat refused for the node's standing, logged once until a heartbeat is accepted. Only a hint,
  /// since the coordinator adds no authority: the worker stops claiming, which the coordinator would refuse, and
  /// stops nothing it runs. The coordinator answered, so this is no outage.
  private func standingRefused(_ reason: String) {
    if standingRefusal == nil {
      environment.logger.warning("standing_refused", metadata: ["reason": "\(reason)"])
    }
    standingRefusal = reason
    coordinatorAnswered()
  }

  /// Whether `problem`, refusing a heartbeat, says the coordinator's roster has taken this node out of service:
  /// `signer_not_active` or `signer_expired`, or `stale_epoch` carrying no rosters to a worker that holds one, since
  /// a node in service behind an epoch rise is sent them (docs/spec/job-queue.md, "Rosters").
  private func refusesStanding(_ problem: CoordinatorProblem) -> Bool {
    guard problem.status == 403 else { return false }
    switch problem.reason {
    case "signer_not_active", "signer_expired": return true
    case "stale_epoch": return roster.held != nil && problem.rosters == nil
    default: return false
    }
  }

  /// Whether `problem`, refusing a heartbeat that reported the guard's `state`, is one the coordinator may count
  /// toward the node's liveness (docs/spec/job-queue.md, "Node liveness"):
  ///
  /// - `stale_heartbeat` to a heartbeat signed while the worker was set back, `holding` or `behind` its mark, as the
  ///   coordinator judges it. The coordinator counts it only when, besides, the node is not lost, the heartbeat's
  ///   mark is at or past the last heartbeat it took and above its floor, and the credit is recorded.
  /// - a refusal for its time, `expired` or `not_yet_valid`, whatever the state. Only a session carries a heartbeat
  ///   to the coordinator, which judges no heartbeat's time outside one, so the refusal came in the session. The
  ///   coordinator counts it only when, besides, its frame came soon enough after the one before, the node may
  ///   heartbeat, is not lost, and the credit is recorded.
  ///
  /// Neither is anything the worker can tell.
  private static func countsTowardLiveness(
    _ problem: CoordinatorProblem, signedWhile state: HeartbeatClockState
  ) -> Bool {
    (problem.status == 409 && problem.reason == "stale_heartbeat" && (state == .holding || state == .behind))
      || isRefusedForItsTime(problem)
  }

  /// Ends any outage raised: the coordinator answered a heartbeat by taking it, by refusing it for the node's
  /// standing, or by refusing it in a way it may count toward the node's liveness: as stale when it was signed while
  /// this worker was set back, or for its time. Any other refusal is not enough: the coordinator counts none of them,
  /// so to it the node is suspect all the same.
  private func coordinatorAnswered() {
    if unreachableRaised {
      unreachableRaised = false
      environment.logger.info(
        "coordinator_reachable", metadata: ["unanswered_seconds": "\(uptime.seconds - lastAnsweredAt)"])
    }
    lastAnsweredAt = uptime.seconds
    metrics.set(MetricCatalog.workerCoordinatorUnansweredSeconds, to: 0)
  }

  /// Raises `clock_skew_suspected` for a refusal for a request's time window, once per episode, and not while a
  /// publication's episode has raised it.
  func suspectClockSkew(_ problem: CoordinatorProblem) -> Bool {
    guard Self.isRefusedForItsTime(problem) else { return false }
    if !clockSkewRaised, !publicationClockSkewRaised {
      environment.alerts(.clockSkewSuspected(reason: problem.reason))
    }
    clockSkewRaised = true
    return true
  }

  /// Raises `clock_skew_suspected` for a prekey publication refused for its time window, unless already raised,
  /// once until a publication is accepted: heartbeats accepted meanwhile do not end the episode, since it is the
  /// prekey's time that is refused.
  func suspectPublicationClockSkew(_ problem: CoordinatorProblem) -> Bool {
    guard Self.isRefusedForItsTime(problem) else { return false }
    if !publicationClockSkewRaised, !clockSkewRaised {
      environment.alerts(.clockSkewSuspected(reason: problem.reason))
    }
    publicationClockSkewRaised = true
    return true
  }

  /// Ends a publication's clock-skew episode: the coordinator held a prekey the worker sent.
  func publicationAccepted() {
    publicationClockSkewRaised = false
    clocksAgree()
  }

  private static func isRefusedForItsTime(_ problem: CoordinatorProblem) -> Bool {
    problem.status == 400 && clockSkewReasons.contains(problem.reason)
  }

  /// Ends a clock-skew episode: the coordinator took a request's time.
  func clocksAgree() {
    clockSkewRaised = false
    publicationAwaitsClocks = false
  }

  /// A failure of the worker's own state, not the coordinator's: logged, then the loop goes on after a heartbeat
  /// interval.
  func pause(after error: any Error) async {
    environment.logger.error("worker_loop_failed", metadata: ["error": "\(error)"])
    try? await environment.clock.sleep(for: .seconds(JobObjects.heartbeatInterval))
  }

  // MARK: Heartbeats

  /// Sends heartbeats until one is answered definitively, applying every roster delivered. Each send is a fresh
  /// heartbeat, since the coordinator refuses a repeat as `replayed`, except after `roster_changed`, which asks for
  /// the same bytes again. A worker still behind the coordinator's roster after a reply, or one that caught up from
  /// an authenticated refusal, heartbeats again at once. So does one the coordinator reports `unmeasured`, once a
  /// round, after an answer with its times: the next heartbeat's echo completes the coordinator's reading, as it
  /// must after the coordinator starts before it offers the node work.
  func heartbeat() async throws {
    if try await exchangeHeartbeats() { try await exchangeHeartbeats() }
    try enforceStanding()
    // Results kept for the node's standing, or left by an outage, are tried again with every heartbeat.
    scheduleDelivery()
    try maintainPrekeys()
  }

  /// Whether the last answer asked for the echo of its times at once.
  @discardableResult
  private func exchangeHeartbeats() async throws -> Bool {
    var backoff = Backoff()
    var again: SignedHeartbeat?
    while true {
      try Task.checkCancellation()
      // Signed once the heartbeat can leave at once, so its sent time is when its exchange begins, not when it
      // began to wait behind another request.
      let (answer, heartbeat) = try await environment.transport.send(making: { [again] in
        try await self.signHeartbeat(again: again)
      })
      let answeredAt = environment.clockGuard.elapsed
      // With no roster held, nothing else would say why the heartbeats stopped: no `roster_stale` is raised.
      heartbeatWithheld = answer == .heldBack && roster.held != nil && !roster.isFresh(at: now)
      let (listed, signed, signedState) = (heartbeat.listed, heartbeat.signed, heartbeat.state)
      again = nil
      switch answer {
      case .heartbeat(let reply):
        measureClock(signed, answeredAt: answeredAt, times: reply.clock, took: true)
        reportClockStanding(reply.clockStanding)
        heartbeatAnswered()
        clocksAgree()
        coordinatorHolds(reply.prekeyID)
        maximumClaimWait = min(
          max(reply.maximumClaimWaitSeconds, environment.limits.claimWaitBounds.lowerBound),
          environment.limits.claimWaitBounds.upperBound
        )
        // Rosters first, so the answers and a reset are judged under the newest roster.
        let moved = roster.receive(reply.rosters)
        if let reset = reply.clockReset { applyClockReset(reset, from: .heartbeat) }
        try await settle(reply.attempts, listed: Set(listed))
        guard moved, (roster.held?.head.rosterVersion ?? 0) < reply.rosters.rosterVersion else {
          return reply.clock != nil && reply.clockStanding?.standing == .unmeasured
        }
        backoff = Backoff()
      case .refused(let problem):
        let counted = Self.countsTowardLiveness(problem, signedWhile: signedState)
        measureClock(signed, answeredAt: answeredAt, times: problem.clock, took: false)
        _ = suspectClockSkew(problem)
        // A worker with no roster yet signs under epoch 0, which is always stale: expected, not a warning.
        let bootstrapping = roster.held == nil && problem.reason == "stale_epoch"
        let moved = problem.rosters.map { roster.receive($0) } ?? false
        // A reset applied lowers the mark: the next heartbeat reports it, and is accepted (docs/spec/time.md).
        let reset = problem.clockReset.map { applyClockReset($0, from: .heartbeat) } ?? false
        if problem.isRosterChanged {
          countResend(of: .heartbeat)
          again = heartbeat
        }
        if problem.isRetryable {
          try await environment.clock.sleep(
            for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
          continue
        }
        if counted { coordinatorAnswered() }
        if refusesStanding(problem) {
          standingRefused(problem.reason)
        } else {
          environment.logger.log(
            level: bootstrapping ? .info : .warning, "heartbeat_refused",
            metadata: ["reason": "\(problem.reason)"])
        }
        guard moved || reset else { return false }
        backoff = Backoff()
      case .unreachable, .notSent, .heldBack, .offer, .noOffer, .accepted, .prekeyHeld:
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
    }
  }

  /// The heartbeat to send now: `again` while it is valid, otherwise one signed afresh, listing the attempts not yet
  /// ended, with the guard's state as it is now.
  private func signHeartbeat(again: SignedHeartbeat?) throws -> (CoordinatorRequest, SignedHeartbeat) {
    if let again, again.request.expiresAt > now { return (.heartbeat(again.request.encoded), again) }
    readSwap()
    let listed = try listedAttempts()
    let signed = environment.clockGuard.rawReading()
    let clock = HeartbeatClock(
      environment.clockGuard.status, appliedReset: environment.clockGuard.appliedReset,
      sentAt: signed.milliseconds, lastExchange: clockOffset.lastExchange)
    let body = HeartbeatBody(capacity: environment.capacity, running: listed, clock: clock)
    let request = try requestSigner.sign(.heartbeat, at: signed.instant, body: body, under: roster.held)
    let heartbeat = SignedHeartbeat(request: request, listed: listed, signed: signed, state: clock.state)
    return (.heartbeat(request.encoded), heartbeat)
  }

  // MARK: Directory

  /// The roster held, once fresh by the bound the worker claims by: as it is, or after catching up through the
  /// directory, which is asked once a heartbeat interval at most while the roster is past the bound.
  /// ``ClientFailure/rosterStale`` while it is past the bound even then, or none is held; the asking's own failure,
  /// such as no answer, when it failed. Within the interval, the last asking's failure again.
  func freshRoster(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    if let held = roster.held, roster.isFresh(at: now) { return held }
    // A session kept open past the bound asks before every request, and each directory read is charged to the
    // worker's request budget.
    if let asked = staleCatchUp, uptime.seconds - asked.at < JobObjects.heartbeatInterval {
      throw asked.failure
    }
    let askedAt = uptime.seconds
    staleCatchUp = (askedAt, .rosterStale)
    let failure: ClientFailure
    do {
      let held = try await catchUp(through: carrier)
      if roster.isFresh(at: now) {
        staleCatchUp = nil
        return held
      }
      failure = .rosterStale
    } catch {
      failure = error
    }
    staleCatchUp = (askedAt, failure)
    throw failure
  }

  /// Asks the signed directory for the rosters after the newest held, each request signed under the roster held,
  /// until the worker holds the coordinator's current roster or the coordinator has nothing newer, and adopts every
  /// roster and checkpoint delivered that verifies, as from a heartbeat's reply but under source `directory`. A
  /// refusal that carries rosters, as to a worker behind an epoch, is caught up from too; one for a roster changed
  /// under the request is sent once more. The roster held then; ``ClientFailure/rosterStale`` when none is.
  func catchUp(through carrier: any DirectoryCarrier) async throws(ClientFailure) -> HeldRoster {
    var resentAfterRosterChange = false
    while true {
      let request: SignedRequest
      do {
        request = try requestSigner.sign(.directoryRequest, body: DirectoryRequestBody(), under: roster.held)
      } catch {
        throw .signingFailed
      }
      let answer: CarrierAnswer<DeliveredRosters>
      do {
        answer = try await carrier.directory(request.encoded)
      } catch {
        throw .unreachable
      }
      let (delivered, refusal): (DeliveredRosters?, CoordinatorProblem?) =
        switch answer {
        case .answer(let rosters): (rosters, nil)
        case .refused(let problem): (problem.rosters, problem)
        }
      if let delivered, roster.receive(delivered, from: .directory) {
        if (roster.held?.head.rosterVersion ?? 0) >= delivered.rosterVersion { break }
        continue
      }
      guard let refusal else { break }
      if refusal.isRosterChanged, !resentAfterRosterChange {
        resentAfterRosterChange = true
        continue
      }
      throw .refused(refusal)
    }
    guard let held = roster.held else { throw .rosterStale }
    return held
  }

  // MARK: Claims

  /// Sends one claim, if the worker may claim, and returns its answer. The same bytes are sent again after a
  /// failure while they are valid, so a lost answer gets the same offer again.
  func claim() async throws -> ClaimOutcome {
    guard maximumClaimWait != nil, standingRefusal == nil, clockRefusal == nil, roster.permitsClaims(at: now),
      try hasRoom()
    else {
      return .notClaiming
    }
    guard clockOffsetMeasured else {
      clockUnmeasured()
      return .notClaiming
    }
    let wait = claimWait
    var backoff = Backoff()
    var request = try requestSigner.sign(.jobClaim, body: ClaimBody(waitSeconds: wait), under: roster.held)
    while true {
      try Task.checkCancellation()
      switch await environment.transport.send(.claim(request.encoded)) {
      case .offer(let offer):
        claimSignedBeforeReset = false
        return .offer(offer)
      case .noOffer:
        claimSignedBeforeReset = false
        return .noOffer
      case .refused(let problem) where problem.isRetryable:
        if problem.isRosterChanged { countResend(of: .jobClaim) }
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: honoredRetryAfter(problem), random: environment.random))
      case .refused(let problem):
        claimRefused(problem.reason)
        return .refused(problem.reason)
      case .unreachable, .notSent, .heldBack, .heartbeat, .accepted, .prekeyHeld:
        try await environment.clock.sleep(
          for: backoff.next(retryAfterSeconds: nil, random: environment.random))
      }
      // The clock may have come to refuse new work during the back-off, a heartbeat been refused for the node's
      // standing, or the roster gone past the bound: a coordinator answering `rate_limited` until it did must not
      // get a claim sent under a stale roster.
      guard clockRefusal == nil, standingRefusal == nil, roster.permitsClaims(at: now) else {
        return .notClaiming
      }
      if request.expiresAt <= now {
        request = try requestSigner.sign(.jobClaim, body: ClaimBody(waitSeconds: wait), under: roster.held)
      }
    }
  }

  /// Logs `claim_refused`, but a refusal as `signed_before_reset` only when the claim before was not refused so.
  private func claimRefused(_ reason: String) {
    let signedBeforeReset = reason == "signed_before_reset"
    defer { claimSignedBeforeReset = signedBeforeReset }
    guard !(signedBeforeReset && claimSignedBeforeReset) else { return }
    environment.logger.warning("claim_refused", metadata: ["reason": "\(reason)"])
  }

  /// The wait a claim asks for: the coordinator's maximum, already held to the configured bounds.
  private var claimWait: Int64 { maximumClaimWait ?? 0 }

  /// Whether one more job of the smallest size could fit: any memory not held by admitted or running attempts.
  private func hasRoom() throws -> Bool {
    try environment.database.withConnection { try $0.heldResources() }.memoryBytes
      < environment.capacity.memoryBytes
  }

  // MARK: Helpers

  var heldRoster: HeldRoster? { roster.held }

  /// Drops the checkpoint held when it was issued after `time`; the issue time of the one dropped.
  func dropCheckpoint(issuedAfter time: Int64) throws(RosterStoreError) -> Int64? {
    try roster.dropCheckpoint(issuedAfter: time)
  }

  /// The version of the roster held; nil before the first.
  var heldRosterVersion: UInt64? { roster.held?.head.rosterVersion }

  /// The verifier for the roster held now.
  var currentVerifier: WorkerVerifier? { roster.verifier }

  var currentTime: Int64 { now }

  var standing: NodeStanding { roster.standing(at: now) }

  func isActive(_ id: String, at time: Int64) -> Bool { roster.isActive(id, at: time) }

  private var now: Int64 { wholeSeconds(environment.clockGuard.clock.now()) }

  /// Why the clock's state refuses new work now, nil while it takes work (docs/spec/time.md, "States"): the worker
  /// then claims nothing, refuses offers and starts for the clock, and makes no prekey, and goes on with the rest.
  var clockRefusal: String? { environment.clockGuard.status.state.refusalReason }

  /// The `Retry-After` a refusal gives, held to the configured ceiling: a coordinator cannot park the worker.
  func honoredRetryAfter(_ problem: CoordinatorProblem) -> Int64? {
    problem.retryAfterSeconds.map { min($0, environment.limits.retryAfterCeilingSeconds) }
  }

  private func listedAttempts() throws -> [AttemptReference] {
    try environment.database.withConnection { try $0.listedAttempts() }
  }

  /// Counts and logs a request sent again, unchanged, because the roster changed under it. Not an alert: the
  /// coordinator asks for it.
  func countResend(of objectType: ObjectType) {
    metrics.increment(
      MetricCatalog.workerRequestsResentTotal,
      labels: [LabelValue(ObjectTypeLabel(objectType)), LabelValue(Reason.rosterChanged)])
    environment.logger.info(
      "request_resent_roster_changed", metadata: ["object_type": "\(objectType.name)"])
  }
}

/// Why the worker refused to start.
public enum WorkerStartError: Error, CustomStringConvertible {
  /// What the last process left could not be settled: running on could run an attempt twice or lose a result.
  case recoveryFailed(any Error)
  /// The scrape listener was configured and failed, such as on an address it cannot bind: a scrape that never
  /// answers would go unnoticed.
  case scrapeListenerFailed(any Error)

  public var description: String {
    switch self {
    case .recoveryFailed(let error): "worker recovery failed: \(error)"
    case .scrapeListenerFailed(let error): "the metrics scrape listener failed: \(error)"
    }
  }
}

/// A heartbeat as it was signed: what it listed, the raw clock it was signed at, and the guard's state it reported,
/// which the coordinator judges it by.
struct SignedHeartbeat: Sendable {
  let request: SignedRequest
  let listed: [AttemptReference]
  let signed: RawReading
  let state: HeartbeatClockState
}

/// What a claim came to.
enum ClaimOutcome: Equatable, Sendable {
  case offer(Offer)
  case noOffer
  case refused(String)
  /// No claim was sent: no heartbeat answered yet, the roster does not let the node claim, its clock refuses new
  /// work or is not yet measured within its refuse limit, or it has no room.
  case notClaiming
}

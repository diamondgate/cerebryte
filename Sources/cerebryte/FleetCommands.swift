import ArgumentParser
import CerebryteAPI
import CerebryteClient
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import Foundation
import Logging

struct Whoami: Command {
  static let configuration = CommandConfiguration(
    abstract:
      "Show this client's identity, its roster, and how far the coordinator's clock is from this one.",
    discussion: """
      Opens a session, which sends no request, and reports what the client holds: its id and kind, how its key is \
      protected as the roster records it, the roster's version and how old its checkpoint is, and the clock \
      offset the handshake showed. A clock further off than the warning bound is reported on standard error: \
      signed requests carry their time, and a coordinator or worker refuses those too far from its own.
      """)

  @OptionGroup var global: GlobalOptions

  @Option(help: "Warn when the clocks are further apart than this many seconds, 1 to 120.")
  var clockOffsetWarningSeconds: Int64 = 30

  func validate() throws {
    guard (1...120).contains(clockOffsetWarningSeconds) else {
      throw ValidationError("--clock-offset-warning-seconds must be 1 to 120.")
    }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      let opened = try await Self.opened(invocation)
      let identity = Identity(invocation, session: opened)
      if global.json {
        invocation.environment.terminal.write(try identity.json(), to: .output)
      } else {
        invocation.print(lines: identity.lines)
      }
      if abs(opened.clockOffsetSeconds) > clockOffsetWarningSeconds {
        invocation.warn(
          "clock_offset: the coordinator's clock is \(opened.clockOffsetSeconds) s from this one, more than "
            + "\(clockOffsetWarningSeconds) s; check both clocks")
      }
    }
  }

  private static func opened(_ invocation: Invocation) async throws(Failure) -> OpenedSession {
    do {
      return try await invocation.session.openedSession()
    } catch {
      throw Failure(error)
    }
  }

  /// What whoami reports. Its JSON is the client's own: no API answer carries it.
  private struct Identity: Encodable {
    let identity_id: String
    let kind: String
    let status: String
    let key_protection: [String: String]
    let roster_version: UInt64
    let checkpoint_issued_at: Int64?
    let checkpoint_age_seconds: Int64?
    let checkpoint_bound_seconds: Int64
    let coordinator: String
    let clock_offset_seconds: Int64

    init(_ invocation: Invocation, session: OpenedSession) {
      let held = invocation.roster.held
      let entry = held.head.document.identities.first { $0.id == invocation.identity.id }
      let now = wholeSeconds(invocation.environment.wallClock.now())
      identity_id = invocation.identity.id
      kind = entry?.kind.rawValue ?? "unknown"
      status = entry?.status.rawValue ?? "unknown"
      key_protection =
        entry.map {
          [
            "mldsa": $0.identityKey.protection.mldsa.rawValue,
            "ecdsa": $0.identityKey.protection.ecdsa.rawValue,
          ]
        } ?? [:]
      roster_version = held.head.rosterVersion
      checkpoint_issued_at = held.checkpoint?.issuedAt
      checkpoint_age_seconds = held.checkpoint.map { now - $0.issuedAt }
      checkpoint_bound_seconds = RosterStaleness.otherWorkBound
      coordinator = session.responder
      clock_offset_seconds = session.clockOffsetSeconds
    }

    var lines: [String] {
      let protection = ["mldsa", "ecdsa"].map { "\($0) \(key_protection[$0] ?? "unknown")" }
      let checkpoint =
        checkpoint_age_seconds.map {
          "\($0) s old, bound \(checkpoint_bound_seconds) s"
        } ?? "none"
      return [
        "identity_id: \(identity_id)",
        "kind: \(kind)",
        "status: \(status)",
        "key_protection: \(protection.joined(separator: ", "))",
        "roster_version: \(roster_version)",
        "roster_checkpoint: \(checkpoint)",
        "coordinator: \(coordinator)",
        "clock_offset_seconds: \(clock_offset_seconds)",
      ]
    }

    func json() throws(Failure) -> String {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      do {
        if let safe = Text.terminalSafe(json: try encoder.encode(self)) { return safe }
      } catch {
        throw .local("the identity does not encode: \(error)")
      }
      throw .local("the identity does not encode as JSON")
    }
  }
}

struct Policy: Command {
  static let configuration = CommandConfiguration(
    abstract: "Show the scheduling policy: every setting in force, its bounds, and the tuning applied.",
    discussion: "Needs policy.read in the roster.")

  @OptionGroup var global: GlobalOptions

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await invocation.reading { () async throws(Failure) in try await Self.show(invocation) }
    }
  }

  private static func show(_ invocation: Invocation) async throws(Failure) {
    let answer = try await invocation.call { try await invocation.api.getSchedulingTuning() }
    let policy: Components.Schemas.SchedulingPolicy
    switch answer {
    case .ok(let ok): policy = try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    guard !invocation.printsJSON else { return try invocation.printAnswer() }
    invocation.print(lines: lines(policy))
  }

  private static func lines(_ policy: Components.Schemas.SchedulingPolicy) -> [String] {
    let tuning =
      policy.tuning.map {
        "signed by \($0.signer), applied \(Text.time($0.applied_at)), content hash "
          + Data($0.content_hash.data).base64EncodedString()
      } ?? "none; every setting is its default"
    var lines = ["roster_version: \(policy.roster_version)", "tuning: \(tuning)"]
    let effective = policy.effective
    let bounds = policy.bounds
    let settings: [(String, Int64, Components.Schemas.TuningBound?)] = [
      ("offer_timeout_seconds", effective.offer_timeout_seconds, bounds?.offer_timeout_seconds),
      (
        "maximum_claim_wait_seconds", effective.maximum_claim_wait_seconds, bounds?.maximum_claim_wait_seconds
      ),
      ("sweep_interval_seconds", effective.sweep_interval_seconds, bounds?.sweep_interval_seconds),
      (
        "node_suspect_after_seconds", effective.node_suspect_after_seconds, bounds?.node_suspect_after_seconds
      ),
      ("node_lost_after_seconds", effective.node_lost_after_seconds, bounds?.node_lost_after_seconds),
      ("runtime_grace_seconds", effective.runtime_grace_seconds, bounds?.runtime_grace_seconds),
      ("queued_limit", effective.queued_limit, bounds?.queued_limit),
      ("live_attempt_limit", effective.live_attempt_limit, bounds?.live_attempt_limit),
      ("waiting_claims_per_node", effective.waiting_claims_per_node, bounds?.waiting_claims_per_node),
      ("unstarted_offers_per_node", effective.unstarted_offers_per_node, bounds?.unstarted_offers_per_node),
      (
        "abandoned_offers_before_exclusion", effective.abandoned_offers_before_exclusion,
        bounds?.abandoned_offers_before_exclusion
      ),
    ]
    for (name, value, bound) in settings {
      let range = bound.map { " (bounds \($0.min) to \($0.max))" } ?? " (not tunable)"
      lines.append("\(name): \(value)\(range)")
    }
    let backoff = effective.retry_backoff_seconds.map(String.init).joined(separator: ", ")
    let backoffBound =
      bounds?.retry_backoff_seconds.map {
        " (bounds \($0.min) to \($0.max), at most \($0.max_steps) steps)"
      } ?? " (not tunable)"
    lines.append("retry_backoff_seconds: [\(backoff)]\(backoffBound)")
    return lines
  }
}

struct Metrics: Command {
  static let configuration = CommandConfiguration(
    abstract: "Show the coordinator's metrics: every series it counts, as Prometheus text or as JSON.",
    discussion: """
      Needs metrics.read in the roster. --format text, the default, prints the text exposition format, version \
      0.0.4, which a file-based collector can take on a schedule; --format json, or --json, prints the API's JSON \
      (docs/spec/metrics.md, "Formats"). --node prints one worker's newest report instead, as the coordinator \
      holds it, as that node's series or as JSON. The coordinator only relays reports: --verify checks the \
      node's own signature on it against this client's roster, read again from the directory first, and \
      refuses one that does not verify. Standard error says when the report was signed and how long ago, and \
      warns report_old past --max-age-seconds.
      """)

  enum Format: String, ExpressibleByArgument, CaseIterable {
    case text
    case json
  }

  @OptionGroup var global: GlobalOptions

  @Option(help: "text or json. Default: json with --json, else text.")
  var format: Format?

  @Option(help: "Show this node's newest metrics report, as the coordinator holds it.")
  var node: String?

  @Flag(
    help: "With --node: verify the node's signature on its report first, and refuse one that does not verify."
  )
  var verify = false

  @Option(
    help: """
      With --node: warn when the report was signed longer ago than this many seconds, 60 to 3600. Default: 180, \
      the coordinator's default stale bound.
      """)
  var maxAgeSeconds: Int64?

  /// The coordinator's default bound for a report to go stale, the heartbeat's lost threshold.
  static let defaultMaxAgeSeconds: Int64 = 180
  static let maxAgeSecondsRange: ClosedRange<Int64> = 60...3_600

  func validate() throws {
    if global.json, format == .text { throw ValidationError("--json and --format text ask for two formats.") }
    if verify, node == nil { throw ValidationError("--verify checks a node's report: give --node.") }
    if let maxAgeSeconds {
      guard node != nil else {
        throw ValidationError("--max-age-seconds is for a node's report: give --node.")
      }
      guard Self.maxAgeSecondsRange.contains(maxAgeSeconds) else {
        throw ValidationError("--max-age-seconds must be 60 to 3600.")
      }
    }
    // Its series are labeled with it, and `other` is the label of the series past a family's node cap.
    if let node, MetricNodeID(node) == nil {
      throw ValidationError("--node must be a node's roster id, and not other.")
    }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    let format = format ?? (global.json ? .json : .text)
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await invocation.reading { () async throws(Failure) in
        if let node {
          try await NodeReportView.show(
            node, verifying: verify, asJSON: format == .json,
            maxAgeSeconds: maxAgeSeconds ?? Self.defaultMaxAgeSeconds, invocation)
          return
        }
        switch format {
        case .json: try await Self.showJSON(invocation)
        case .text: try await Self.showText(invocation)
        }
      }
    }
  }

  /// The API's JSON, once it decodes as a snapshot.
  private static func showJSON(_ invocation: Invocation) async throws(Failure) {
    let answer = try await invocation.call { try await invocation.api.getMetrics() }
    switch answer {
    case .ok(let ok): _ = try invocation.decoded { try ok.body.json }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    try invocation.printAnswer()
  }

  /// The text as it came, each line printed so that it cannot drive the terminal.
  private static func showText(_ invocation: Invocation) async throws(Failure) {
    let answer = try await invocation.call { try await invocation.api.getMetricsText() }
    switch answer {
    case .ok(let ok): _ = try invocation.decoded { try ok.body.plainText }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    guard let text = String(validating: try invocation.lastAnswerBody(), as: UTF8.self) else {
      throw .outcomeUnknown("invalid_response")
    }
    // Lines end at each line feed, as the format has them: as characters, a carriage return and a line feed are one.
    var lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map {
      String(String.UnicodeScalarView($0))
    }
    if lines.last == "" { lines.removeLast() }
    invocation.print(lines: lines)
  }
}

/// One node's newest metrics report, as `metrics --node` prints it (docs/cli.md, "Metrics").
private enum NodeReportView {
  static func show(
    _ node: String, verifying: Bool, asJSON: Bool, maxAgeSeconds: Int64, _ invocation: Invocation
  ) async throws(Failure) {
    let report = try await fetched(node, invocation)
    let read = verifying ? try await verified(report, of: node, invocation) : try unchecked(report, of: node)
    let kept = read.body.samples.compactMap {
      ReportedSample(name: $0.name, labels: $0.labels, value: $0.value)
    }
    guard let id = MetricNodeID(node) else {
      throw .usage("--node must be a node's roster id, and not other.")
    }
    let families = MetricsSnapshot.families(of: kept, node: id)
    if asJSON {
      try printJSON(ReportLine(node: node, read: read, families: families), invocation)
    } else {
      let snapshot = MetricsSnapshot(
        process: .init(
          role: .worker, nodeID: node, version: "", startedAt: Double(read.body.startedAt),
          collectedAt: Double(read.body.collectedAt)),
        families: families)
      let lines = PrometheusTextEncoder.encode(snapshot).split(separator: "\n").map(String.init)
      invocation.print(lines: lines)
    }
    warnOfAge(read, of: node, maxAgeSeconds: maxAgeSeconds, invocation)
  }

  /// When the report was signed, how long ago on this client's clock, and the run it counts: on standard error in
  /// every format, so a report served as current but minutes old is seen as such.
  private static func warnOfAge(
    _ read: Read, of node: String, maxAgeSeconds: Int64, _ invocation: Invocation
  ) {
    let name = Text.printable(node)
    let age = wholeSeconds(invocation.environment.wallClock.now()) - read.signedAt
    let ago = age >= 0 ? "\(age) s ago" : "\(-age) s ahead of this client's clock"
    let facts =
      "signed at \(Text.time(read.signedAt)) (\(ago)), sequence \(read.body.sequence), started_at "
      + Text.time(read.body.startedAt)
    if read.verified {
      invocation.warn("report_verified: node \(name) \(facts)")
    } else {
      invocation.warn(
        "report_not_verified: node \(name)'s report as the coordinator holds it: \(facts); --verify checks the "
          + "node's own signature")
    }
    if age > maxAgeSeconds {
      invocation.warn(
        "report_old: node \(name)'s report was signed \(age) s ago, more than \(maxAgeSeconds) s; the node may "
          + "have stopped reporting, or the coordinator may be serving an older report")
    }
  }

  /// A report, and when it was signed, with whether the client verified it.
  struct Read {
    let body: NodeMetricsBody
    let signedAt: Int64
    let verified: Bool
  }

  /// The report's exact bytes, as the coordinator served them.
  private static func fetched(_ node: String, _ invocation: Invocation) async throws(Failure) -> Data {
    let answer = try await invocation.call {
      try await invocation.api.getNodeMetricsReport(path: .init(nodeId: node))
    }
    switch answer {
    case .ok(let ok):
      _ = try invocation.decoded { try ok.body.application_vnd_period_cerebryte_period_signed_hyphen_object }
    case .default(let status, let problem): throw Invocation.refusal(status, problem)
    }
    return try invocation.lastAnswerBody()
  }

  /// The report once it verifies under the roster the directory serves now: one within its freshness bound may
  /// predate the node's suspension.
  private static func verified(_ report: Data, of node: String, _ invocation: Invocation)
    async throws(Failure)
    -> Read
  {
    _ = try await invocation.readDirectory()
    switch ReportCheck.verdict(on: report, of: node, under: invocation.roster.held) {
    case .verified(let body, let signedAt):
      return Read(body: body, signedAt: signedAt, verified: true)
    case .unverified(let reason):
      throw .noted(
        .refused(reason: "report_unverified", status: nil),
        "\(reason): node \(Text.printable(node))'s report as the coordinator served it does not verify against "
          + "this client's roster; do not trust it")
    }
  }

  /// The report as served, read but not checked.
  private static func unchecked(_ report: Data, of node: String) throws(Failure) -> Read {
    guard let object = try? SignedObject(parsing: report),
      let body = try? StrictJSONBody.decode(NodeMetricsBody.self, from: object.body)
    else { throw .outcomeUnknown("invalid_response") }
    return Read(body: body, signedAt: object.header.issuedAt, verified: false)
  }

  private static func printJSON(_ line: ReportLine, _ invocation: Invocation) throws(Failure) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    guard let encoded = try? encoder.encode(line) else { throw .outcomeUnknown("invalid_response") }
    try invocation.printAnswer(encoded)
  }
}

/// What `metrics --node --json` prints: the report's own fields, and its series as the API's JSON has them.
private struct ReportLine: Encodable {
  let node_id: String
  let started_at: Int64
  let sequence: Int64
  let collected_at: Int64
  let signed_at: Int64
  let verified: Bool
  let families: [MetricsSnapshot.Family]

  init(node: String, read: NodeReportView.Read, families: [MetricsSnapshot.Family]) {
    node_id = node
    started_at = read.body.startedAt
    sequence = read.body.sequence
    collected_at = read.body.collectedAt
    signed_at = read.signedAt
    verified = read.verified
    self.families = families
  }
}

import ArgumentParser
import CerebryteAPI
import CerebryteClient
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
      (docs/spec/metrics.md, "Formats").
      """)

  enum Format: String, ExpressibleByArgument, CaseIterable {
    case text
    case json
  }

  @OptionGroup var global: GlobalOptions

  @Option(help: "text or json. Default: json with --json, else text.")
  var format: Format?

  func validate() throws {
    if global.json, format == .text { throw ValidationError("--json and --format text ask for two formats.") }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    let format = format ?? (global.json ? .json : .text)
    try await Invocation.run(global, in: environment, logger: logger) {
      (invocation) async throws(Failure) -> Void in
      try await invocation.reading { () async throws(Failure) in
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

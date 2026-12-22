import CerebryteAPI
import CerebryteAgent
import CerebryteMetrics
import CerebryteProtocol
import Foundation

/// What a model sees of an answer: identifiers, states, times, counts and the fields named here, never the answer
/// itself. Text a node or the fleet chose freely is returned apart, as untrusted.
enum Projection {
  /// The most samples of one family of a node's report.
  private static let samplesPerFamily = 20

  /// `text` when it is a token, as ids and stable reasons are; a coordinator could put anything in their place.
  static func identifier(_ text: String) -> JSONValue {
    Token.isValid(text) ? .string(text) : .null
  }

  static func fleetHealth(_ snapshot: Components.Schemas.MetricsSnapshot) -> JSONValue {
    var members: [String: JSONValue] = [
      "nodes_by_liveness": counts(snapshot, MetricCatalogue.nodes, by: "liveness", LivenessLabel.self),
      "queue": counts(snapshot, MetricCatalogue.queueJobs, by: "state", OpenJobState.self),
    ]
    let ages = samples(of: MetricCatalogue.nodeHeartbeatAgeSeconds, in: snapshot).compactMap(\.value)
    if let oldest = ages.max() { members["oldest_heartbeat_age_seconds"] = whole(oldest) }
    return .object(members)
  }

  static func nodes(
    _ nodes: [RosterIdentity], metrics: Components.Schemas.MetricsSnapshot
  ) -> JSONValue {
    let heartbeats = samples(of: MetricCatalogue.nodeHeartbeatAgeSeconds, in: metrics)
    let listed = nodes.map { node -> JSONValue in
      var members: [String: JSONValue] = [
        "id": identifier(node.id), "kind": .string(node.kind.rawValue),
      ]
      if let age = heartbeats.first(where: { $0.labels.additionalProperties["node"] == node.id })?.value {
        members["heartbeat_age_seconds"] = whole(age)
      }
      return .object(members)
    }
    return .object(["nodes": .array(listed)])
  }

  static func labels(of nodes: [RosterIdentity]) -> [UntrustedText] {
    let lines = nodes.filter { !$0.labels.isEmpty }.map {
      "\($0.id): \($0.labels.joined(separator: ", "))"
    }
    guard !lines.isEmpty else { return [] }
    return [UntrustedText(label: "node_labels", text: lines.joined(separator: "\n"))]
  }

  /// `read` must be verified: the report of `node`, as the node signed it.
  static func report(_ read: NodeReportRead, of node: MetricNodeID) -> JSONValue {
    let kept = read.body.samples.compactMap {
      ReportedSample(name: $0.name, labels: $0.labels, value: $0.value)
    }
    let families = MetricsSnapshot.families(of: kept, node: node).map { family -> JSONValue in
      let shown = family.samples.prefix(samplesPerFamily).map { sample -> JSONValue in
        // The node is the report's own, said once.
        let labels = sample.labels.filter { $0.key != "node" }
        return .object([
          "labels": .object(labels.mapValues { .string($0) }), "value": whole(sample.value ?? 0),
        ])
      }
      return .object([
        "name": .string(family.name), "sample_count": .integer(Int64(family.samples.count)),
        "samples": .array(shown),
      ])
    }
    return .object([
      "node": .string(node.text), "verified": .bool(read.verified), "signed_at": .integer(read.signedAt),
      "sequence": .integer(read.body.sequence), "families": .array(families),
    ])
  }

  static func jobs(_ page: Components.Schemas.JobPage) -> JSONValue {
    let jobs = page.jobs.map { job -> JSONValue in
      .object([
        "job_id": identifier(job.job_id), "state": .string(job.state.rawValue),
        "band": .string(job.band.rawValue), "job_class": identifier(job.job_class),
        "submitted_at": .integer(job.submitted_at),
      ])
    }
    var members: [String: JSONValue] = ["jobs": .array(jobs)]
    if let next = page.next_cursor { members["next_cursor"] = identifier(next) }
    return .object(members)
  }

  static func job(_ judged: JudgedJob) -> JSONValue {
    let job = judged.job
    var members: [String: JSONValue] = [
      "job_id": identifier(job.job_id), "state": .string(job.state.rawValue),
      "state_reason": identifier(job.state_reason), "band": .string(job.band.rawValue),
      "verified": .bool(false),
    ]
    if case .verified(let body, _) = judged.judgment?.verdict {
      members["verified"] = .bool(true)
      if let exitCode = body.exitCode { members["exit_code"] = .integer(exitCode) }
    }
    return .object(members)
  }

  /// The outcome of the job's result and the reason for it, or why it could not be verified.
  static func result(of judged: JudgedJob) -> [UntrustedText] {
    guard let judgment = judged.judgment else { return [] }
    var lines: [String]
    switch judgment.verdict {
    case .verified(let body, _):
      lines = ["outcome: \(body.outcome.rawValue)"]
      if let reason = body.reason { lines.append("reason: \(reason)") }
    case .unverified(let reason):
      lines = ["outcome: unverified", "reason: \(reason)"]
    }
    if let failure = judgment.rosterRefreshFailure { lines.append("roster not refreshed: \(failure)") }
    return [UntrustedText(label: "result", text: lines.joined(separator: "\n"))]
  }

  static func policy(_ policy: Components.Schemas.SchedulingPolicy) throws(Failure) -> JSONValue {
    var members: [String: JSONValue] = [
      "roster_version": .integer(policy.roster_version), "effective": try numbers(policy.effective),
    ]
    if let bounds = policy.bounds { members["bounds"] = try numbers(bounds) }
    // Not the signed tuning, nor its hash.
    if let tuning = policy.tuning {
      members["tuning"] = .object([
        "signer": identifier(tuning.signer), "applied_at": .integer(tuning.applied_at),
      ])
    }
    return .object(members)
  }

  /// A schema whose every field is a number, under its own names.
  private static func numbers(_ value: some Encodable) throws(Failure) -> JSONValue {
    do {
      return try JSONDecoder().decode(JSONValue.self, from: try JSONEncoder().encode(value))
    } catch {
      throw .readUnanswered("invalid_response")
    }
  }

  private static func samples(
    of family: MetricFamily, in snapshot: Components.Schemas.MetricsSnapshot
  ) -> [Components.Schemas.MetricSample] {
    snapshot.families.first { $0.name == family.exportedName }?.samples ?? []
  }

  /// The value of each series of `family`, under the case of `values` its `label` names.
  private static func counts<Values: MetricLabelEnum>(
    _ snapshot: Components.Schemas.MetricsSnapshot, _ family: MetricFamily, by label: String,
    _ values: Values.Type
  ) -> JSONValue {
    var counts: [String: JSONValue] = [:]
    for sample in samples(of: family, in: snapshot) {
      guard let name = sample.labels.additionalProperties[label], Values(rawValue: name) != nil,
        let value = sample.value
      else { continue }
      counts[name] = whole(value)
    }
    return .object(counts)
  }

  /// A count or a number of seconds, which the API carries as a double. One no `Int64` holds is not either.
  private static func whole(_ value: Double) -> JSONValue {
    Int64(exactly: value.rounded(.down)).map { .integer($0) } ?? .null
  }
}

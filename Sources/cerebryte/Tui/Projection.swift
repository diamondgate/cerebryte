import CerebryteAPI
import CerebryteAgent
import CerebryteDeviceEnrollment
import CerebryteMetrics
import CerebryteProtocol
import Foundation

/// What a model sees of an answer: identifiers, states, times, counts and the fields named here, never the answer
/// itself. Text a node or the fleet chose freely is returned apart, as untrusted.
enum Projection {
  /// The most samples of one family of a node's report.
  private static let samplesPerFamily = 20

  /// The most of a rejected value that is passed on.
  private static let rejectedScalars = 500

  /// A stable reason, as the API's problems and states give them.
  static func isReason(_ text: String) -> Bool { ProblemReason.checked(text) == text }

  static func isJobID(_ text: String) -> Bool { (try? JobView.validate(text)) != nil }

  /// A dotted lowercase name, such as `cerebryte.diagnostic`.
  static func isJobClass(_ text: String) -> Bool {
    text.utf8.count <= 64 && text.wholeMatch(of: #/[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)*/#) != nil
  }

  /// Opaque to the client. The colon is the coordinator's own separator.
  static func isCursor(_ text: String) -> Bool {
    text.wholeMatch(of: #/[A-Za-z0-9_:-]{1,256}/#) != nil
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
        "id": .string(node.id), "kind": .string(node.kind.rawValue),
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

  static func jobs(_ page: Components.Schemas.JobPage) -> (JSONValue, [UntrustedText]) {
    var rejected: [UntrustedText] = []
    let jobs = page.jobs.map { job -> JSONValue in
      .object([
        "job_id": checked(job.job_id, "job_id", isJobID, &rejected),
        "state": .string(job.state.rawValue), "band": .string(job.band.rawValue),
        "job_class": checked(job.job_class, "job_class", isJobClass, &rejected),
        "submitted_at": .integer(job.submitted_at),
      ])
    }
    var members: [String: JSONValue] = ["jobs": .array(jobs)]
    if let next = page.next_cursor {
      let cursor = checked(next, "next_cursor", isCursor, &rejected)
      if cursor != .null { members["next_cursor"] = cursor }
    }
    return (.object(members), rejected)
  }

  static func job(_ judged: JudgedJob) -> (JSONValue, [UntrustedText]) {
    let job = judged.job
    var rejected: [UntrustedText] = []
    var members: [String: JSONValue] = [
      "job_id": checked(job.job_id, "job_id", isJobID, &rejected), "state": .string(job.state.rawValue),
      "state_reason": checked(job.state_reason, "state_reason", isReason, &rejected),
      "band": .string(job.band.rawValue), "verified": .bool(false),
    ]
    if case .verified(let body, _) = judged.judgment?.verdict {
      members["verified"] = .bool(true)
      if let exitCode = body.exitCode { members["exit_code"] = .integer(exitCode) }
    }
    return (.object(members), rejected + result(of: judged))
  }

  /// A submission as the client knows it: its node ids are of the client's roster, its reasons the client's own.
  static func submitted(_ job: SubmittedDiagnostic) -> JSONValue {
    let leftOut = job.leftOut.map { node -> JSONValue in
      .object(["node": .string(node.node), "reason": .string(node.reason)])
    }
    let refused = job.refused.map { prekey -> JSONValue in
      .object(["node": prekey.node.map { .string($0) } ?? .null, "reason": .string(prekey.reason)])
    }
    return .object([
      "job_id": .string(job.jobID), "state": .string(job.state.rawValue),
      "sealed_to": .array(job.sealedTo.map { .string($0) }), "left_out": .array(leftOut),
      "refused": .array(refused),
    ])
  }

  /// `job` as a cancel left it; its id is the one signed.
  static func cancelled(_ job: Components.Schemas.Job) -> (JSONValue, [UntrustedText]) {
    var rejected: [UntrustedText] = []
    let members: [String: JSONValue] = [
      "job_id": checked(job.job_id, "job_id", isJobID, &rejected), "state": .string(job.state.rawValue),
      "state_reason": checked(job.state_reason, "state_reason", isReason, &rejected),
    ]
    return (.object(members), rejected)
  }

  /// The outcome of the job's result and the reason for it, or why it could not be verified.
  private static func result(of judged: JudgedJob) -> [UntrustedText] {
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

  /// - Parameter devices: the ids of the roster held, one of which the tuning's signer must be.
  static func policy(
    _ policy: Components.Schemas.SchedulingPolicy, devices: Set<String>
  ) throws(Failure) -> (JSONValue, [UntrustedText]) {
    var rejected: [UntrustedText] = []
    var members: [String: JSONValue] = [
      "roster_version": .integer(policy.roster_version), "effective": try numbers(policy.effective),
    ]
    if let bounds = policy.bounds { members["bounds"] = try numbers(bounds) }
    // Not the signed tuning, nor its hash.
    if let tuning = policy.tuning {
      members["tuning"] = .object([
        "signer": checked(
          tuning.signer, "signer", { Token.isValid($0) && devices.contains($0) }, &rejected),
        "applied_at": .integer(tuning.applied_at),
      ])
    }
    return (.object(members), rejected)
  }

  /// A schema whose every field is a number, under its own names; anything else is refused.
  static func numbers(_ value: some Encodable) throws(Failure) -> JSONValue {
    guard let encoded = try? JSONEncoder().encode(value),
      let decoded = try? JSONDecoder().decode(JSONValue.self, from: encoded), holdsOnlyNumbers(decoded)
    else { throw .readUnanswered("invalid_response") }
    return decoded
  }

  private static func holdsOnlyNumbers(_ value: JSONValue) -> Bool {
    switch value {
    case .integer, .number: true
    case .array(let items): items.allSatisfy(holdsOnlyNumbers)
    case .object(let members): members.values.allSatisfy(holdsOnlyNumbers)
    case .null, .bool, .string: false
    }
  }

  /// `text` when `isValid`: a coordinator could put anything in a field's place. Otherwise null, and `text` is added
  /// to `rejected` under the field's name.
  private static func checked(
    _ text: String, _ field: String, _ isValid: (String) -> Bool, _ rejected: inout [UntrustedText]
  ) -> JSONValue {
    guard !isValid(text) else { return .string(text) }
    let cut = String(String.UnicodeScalarView(text.unicodeScalars.prefix(rejectedScalars)))
    rejected.append(UntrustedText(label: field, text: cut))
    return .null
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

import CerebryteJobs
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteClient

// The verdict on a node's metrics report as the coordinator serves it (docs/cli.md, "Metrics"): verified only when
// the node asked about signed it, under the client's own roster, holding `node.heartbeat` when it signed. The
// coordinator relays reports; it cannot forge one.

private struct Reports {
  let scene: ClientFleet
  let held: HeldRoster
  let samples = [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 1)]

  init() throws {
    scene = try ClientFleet()
    held = HeldRoster(head: scene.roster, checkpoint: nil)
  }

  var fleet: Fleet { scene.fleet }

  func report(by node: String = Fleet.mac, sequence: Int64 = 3) throws -> Data {
    try fleet.nodeMetrics(by: node, sequence: sequence, samples: samples, rosterVersion: 2)
  }

  func verdict(_ report: Data, of node: String = Fleet.mac, under held: HeldRoster? = nil) -> ReportVerdict {
    ReportCheck.verdict(on: report, of: node, under: held ?? self.held)
  }

  /// The client's roster with `change` applied to `mac-1`'s entry.
  func changingMac(_ change: (inout RosterDocument, Int) -> Void) throws -> HeldRoster {
    let next = try scene.successor(of: scene.roster) { document in
      for index in document.identities.indices where document.identities[index].id == Fleet.mac {
        change(&document, index)
      }
    }
    return HeldRoster(head: next, checkpoint: nil)
  }
}

@Test(.timeLimit(.minutes(1))) func aReportTheNodeSignedIsVerified() throws {
  let reports = try Reports()
  let report = try reports.report()
  #expect(
    reports.verdict(report)
      == .verified(
        NodeMetricsBody(
          runID: Fleet.metricsRunID, startedAt: Fleet.start, sequence: 3,
          collectedAt: reports.fleet.clock.unixSeconds,
          samples: reports.samples),
        signedAt: reports.fleet.clock.unixSeconds))
}

/// A report is held until the node's next one, however long that is: it is judged as of when it was signed.
@Test(.timeLimit(.minutes(1))) func aReportPastItsExpiryIsStillVerified() throws {
  let reports = try Reports()
  let report = try reports.report()
  reports.fleet.clock.advance(by: 86_400)
  guard case .verified = reports.verdict(report) else {
    Issue.record("not verified")
    return
  }
}

/// Whatever the coordinator serves that the node did not sign, or signed for something else, reads unverified: the
/// coordinator's own key signs no report of a worker's.
@Test(.timeLimit(.minutes(1))) func aReportThatDoesNotCheckOutIsUnverified() throws {
  let reports = try Reports()
  let fleet = reports.fleet
  let genuine = try reports.report()
  var altered = genuine
  altered[altered.count - 1] ^= 0x01
  let body = try JSONEncoder().encode(
    NodeMetricsBody(
      runID: Fleet.metricsRunID, startedAt: Fleet.start, sequence: 3, collectedAt: Fleet.start,
      samples: reports.samples))
  let cases: [(String, Data, String)] = [
    ("altered", altered, Fleet.mac),
    ("garbage", Data("not a signed object".utf8), Fleet.mac),
    (
      "foreign key",
      try fleet.sign(
        .nodeMetrics, body: body, by: Fleet.mac, lifetime: 120, rosterVersion: 2,
        signingKey: try SoftwareCompositeSigningKey()), Fleet.mac
    ),
    ("an operator device", try fleet.nodeMetrics(by: Fleet.laptop, rosterVersion: 2), Fleet.laptop),
    (
      "the coordinator, for itself",
      try fleet.sign(
        .nodeMetrics, body: body, by: ClientFleet.coordinator, lifetime: 120, rosterVersion: 2,
        signingKey: reports.scene.coordinatorKey), ClientFleet.coordinator
    ),
    (
      "the coordinator, for the node",
      try fleet.sign(
        .nodeMetrics, body: body, by: ClientFleet.coordinator, lifetime: 120, rosterVersion: 2,
        signingKey: reports.scene.coordinatorKey), Fleet.mac
    ),
    (
      "the coordinator, as the node",
      try fleet.sign(
        .nodeMetrics, body: body, by: Fleet.mac, lifetime: 120, rosterVersion: 2,
        signingKey: reports.scene.coordinatorKey), Fleet.mac
    ),
    (
      "another object type",
      try fleet.sign(.heartbeat, body: body, by: Fleet.mac, lifetime: 120, rosterVersion: 2), Fleet.mac
    ),
    (
      "a body that is not a report",
      try fleet.sign(.nodeMetrics, body: Data("{}".utf8), by: Fleet.mac, lifetime: 120, rosterVersion: 2),
      Fleet.mac
    ),
  ]
  for (name, report, node) in cases {
    guard case .unverified(let reason) = reports.verdict(report, of: node) else {
      Issue.record("\(name) verified")
      continue
    }
    #expect(!reason.isEmpty, "\(name)")
  }
}

/// The coordinator cannot pass one node's genuine report off as another's.
@Test(.timeLimit(.minutes(1))) func anotherNodesReportIsUnverified() throws {
  let reports = try Reports()
  #expect(
    reports.verdict(try reports.report(by: Fleet.otherMac), of: Fleet.mac)
      == .unverified("report_node_mismatch"))
}

/// The client's roster decides: a node suspended since, or without the grant, is not trusted for its report.
@Test(.timeLimit(.minutes(1))) func aReportByANodeNoLongerTrustedForItIsUnverified() throws {
  let reports = try Reports()
  let report = try reports.report()
  let suspended = try reports.changingMac { document, index in document.identities[index].status = .suspended
  }
  #expect(reports.verdict(report, under: suspended) == .unverified("signer_not_active"))
  let ungranted = try reports.changingMac { document, index in
    document.roles.append(
      RosterRole(
        name: "runs-only", builtin: false,
        grants: [Grant(permission: "node.jobs.run", scope: GrantScope(), condition: .none)]))
    document.identities[index].bindings = [RoleBinding(role: "runs-only", scope: nil, expires: nil)]
  }
  #expect(reports.verdict(report, under: ungranted) == .unverified("permission_not_granted"))
}

/// A report signed under an older roster than the client's verifies only while that roster's epoch holds: after an
/// epoch change it reads unverified, and one signed under a roster newer than the client's cannot be judged.
@Test(.timeLimit(.minutes(1))) func aReportFromAnotherEpochOrANewerRosterIsUnverified() throws {
  let reports = try Reports()
  let report = try reports.report()
  let next = try reports.scene.successor(of: reports.scene.roster) { $0.epoch += 1 }
  #expect(
    reports.verdict(report, under: HeldRoster(head: next, checkpoint: nil)) == .unverified("stale_epoch"))
  let ahead = try reports.fleet.nodeMetrics(samples: reports.samples, rosterVersion: 3)
  #expect(reports.verdict(ahead) == .unverified("roster_stale"))
}

/// A report the node signed with times past when it signed it breaks the body's rules, so it reads unverified.
@Test(.timeLimit(.minutes(1))) func aReportTimedPastItsSigningIsUnverified() throws {
  let reports = try Reports()
  let ahead = try reports.fleet.nodeMetrics(
    startedAt: Fleet.start + 121, collectedAt: Fleet.start + 121, samples: reports.samples, rosterVersion: 2)
  #expect(reports.verdict(ahead) == .unverified("invalid_body"))
}

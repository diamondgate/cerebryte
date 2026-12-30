import CerebryteEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteStorage
import Foundation
import Testing
import Yams

@testable import CerebryteQueue

/// The label enums are compiled lists; each of these holds one to the enum or file it is a list of, so a source
/// that gains a value does not leave the label to fall under `other` unnoticed.

private func raw<E: MetricLabelEnum>(_ type: E.Type) -> Set<String> { Set(E.allCases.map(\.rawValue)) }

private func repositoryFile(_ path: String) -> URL {
  URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(path)
}

private func operationIDs() throws -> Set<String> {
  let spec = try #require(
    try Yams.load(
      yaml: String(contentsOf: repositoryFile("Sources/CerebryteAPI/openapi.yaml"), encoding: .utf8))
      as? [String: Any])
  let paths = try #require(spec["paths"] as? [String: [String: Any]])
  return Set(
    paths.values.flatMap(\.values).compactMap { ($0 as? [String: Any])?["operationId"] as? String })
}

@Suite(.timeLimit(.minutes(1)))
struct MetricLabelTieTests {
  @Test(.timeLimit(.minutes(1))) func everySourceReasonHasItsOwnLabelValue() {
    let sources: [String: [String]] = [
      "SignedObjectRejection": SignedObjectRejection.allCases.map(\.rawValue),
      "AuthorizationDenial": AuthorizationDenial.allCases.map(\.rawValue),
      "StrictJSONBodyError": StrictJSONBodyError.allCases.map(\.rawValue),
      "FrameRejection": FrameRejection.allCases.map(\.rawValue),
      "SealedBoxRejection": SealedBoxRejection.allCases.map(\.rawValue),
      "SealingError": SealingError.allCases.map(\.rawValue),
      "QueueRejection": everyQueueRejection.map(\.reason),
      "RosterRejection": everyRosterRejection.map(\.reason),
      "RosterCheckpointRejection": everyCheckpointRejection.map(\.reason),
      "RelayAdmissionRejection": everyRelayAdmissionRejection.map(\.reason),
      "RelayAdmissionLoad": [JobQueue.storedColumnsDisagree],
      "GatewaySignInRejection": everyGatewaySignInRejection.map(\.reason),
      "PrekeyRejection": everyPrekeyRejection.map(\.reason),
      "ClockResetRejection": everyClockResetRejection.map(\.reason),
      "ClockResetRefusal": ClockResetRefusal.allCases.map(\.rawValue),
      "AuthorityRejection": everyAuthorityRejection.map(\.reason),
      "EnrollmentRequestRejection": everyEnrollmentRequestRejection.map(\.reason),
      "PayloadSealRejection": everyPayloadSealRejection.map(\.reason),
      "SessionRejection": everySessionRejection.map(\.reason),
      "ModelRequestRejection": everyModelRequestRejection.map(\.reason),
      "ClockState": ClockState.allCases.compactMap(\.refusalReason),
      "LinkMessageOutcome": [LinkMessageError.unknownOrigin(requestID: 1).outcome].compactMap {
        if case .refusedInAccept(_, _, let reason) = $0 { reason } else { nil }
      },
    ]
    for (source, tokens) in sources {
      let unmapped = Set(tokens.filter { Reason(rawValue: $0).map { $0 == .other || $0 == .none } ?? true })
      #expect(unmapped.isEmpty, "\(source) has reasons the label sends to other: \(unmapped.sorted())")
    }
  }

  @Test(.timeLimit(.minutes(1))) func reasonsOutsideTheLabelCountUnderOther() {
    #expect(Reason(token: "invalid_signature") == .invalidSignature)
    #expect(Reason(token: "something_a_request_carried") == .other)
    #expect(Reason(token: "") == .other)
  }

  @Test(.timeLimit(.minutes(1))) func everyCaseOfEachListIsListed() {
    // Held by the exhaustive switches beside the lists: a case they lack does not compile.
    #expect(Set(everyQueueRejection.map(caseName)).count == everyQueueRejection.count)
    #expect(Set(everyRosterRejection.map(caseName)).count == everyRosterRejection.count)
    #expect(Set(everyCheckpointRejection.map(caseName)).count == everyCheckpointRejection.count)
    #expect(Set(everyRelayAdmissionRejection.map(caseName)).count == everyRelayAdmissionRejection.count)
    #expect(Set(everyGatewaySignInRejection.map(caseName)).count == everyGatewaySignInRejection.count)
    #expect(Set(everyPrekeyRejection.map(caseName)).count == everyPrekeyRejection.count)
    #expect(Set(everyClockResetRejection.map(caseName)).count == everyClockResetRejection.count)
    #expect(Set(everyAuthorityRejection.map(caseName)).count == everyAuthorityRejection.count)
    #expect(Set(everyEnrollmentRequestRejection.map(caseName)).count == everyEnrollmentRequestRejection.count)
    #expect(Set(everyPayloadSealRejection.map(caseName)).count == everyPayloadSealRejection.count)
    #expect(Set(everySessionRejection.map(caseName)).count == everySessionRejection.count)
    #expect(Set(everyModelRequestRejection.map(caseName)).count == everyModelRequestRejection.count)
  }

  @Test(.timeLimit(.minutes(1))) func transitionReasonsAreTheQueuesReasons() {
    #expect(
      raw(TransitionReasonLabel.self).subtracting(["other"]) == Set(TransitionReason.allCases.map(\.rawValue))
    )
  }

  @Test(.timeLimit(.minutes(1))) func everyTransitionReasonIsCountedUnderItsOwnValue() {
    for reason in TransitionReason.allCases {
      #expect(TransitionReasonLabel(reason).rawValue == reason.rawValue, "\(reason.rawValue)")
    }
  }

  /// The reasons of the protocol violations the queue counts per node are `TransitionReason`s, labeled as `Reason`s.
  @Test(.timeLimit(.minutes(1))) func theCountedViolationsHaveTheirOwnReasonValue() {
    for reason in [TransitionReason.startedWithoutAcknowledgment, .fencedNotAssignedToNode] {
      #expect(Reason(token: reason.rawValue).rawValue == reason.rawValue)
    }
  }

  @Test(.timeLimit(.minutes(1))) func objectTypesAreLabeledByName() throws {
    #expect(ObjectTypeLabel(nil) == .none)
    #expect(ObjectTypeLabel(.jobSpec) == .jobSpec)
    #expect(ObjectTypeLabel(try ObjectType("something-new")) == .other)
  }

  @Test(.timeLimit(.minutes(1))) func jobStatesAreTheQueuesStates() {
    let all = Set(JobState.allCases.map(\.rawValue))
    #expect(raw(JobStateLabel.self) == all)
    #expect(raw(OpenJobState.self) == Set(JobState.allCases.filter { !$0.isTerminal }.map(\.rawValue)))
  }

  @Test(.timeLimit(.minutes(1))) func bandsAreTheJobsBands() {
    #expect(raw(BandLabel.self) == Set(Band.allCases.map(\.rawValue)))
  }

  @Test(.timeLimit(.minutes(1))) func sealingChecksAreTheQueuesChecks() {
    #expect(raw(SealingCheckLabel.self) == Set(SealingCheck.allCases.map(\.rawValue)))
  }

  @Test(.timeLimit(.minutes(1))) func permissionsAreTheCatalog() {
    #expect(raw(PermissionLabel.self) == Set(Permission.catalog.map(\.name)))
  }

  /// The types are statics of a struct, so they are read from the file that declares them.
  @Test(.timeLimit(.minutes(1))) func objectTypesAreTheProtocolsTypes() throws {
    let source = try String(
      contentsOf: repositoryFile("Sources/CerebryteProtocol/SignedObject.swift"), encoding: .utf8)
    let marker = "ObjectType(unchecked: \""
    let declared = Set(
      source.components(separatedBy: marker).dropFirst().compactMap {
        $0.split(separator: "\"", maxSplits: 1).first.map(String.init)
      })
    #expect(declared.count > 10)
    #expect(raw(ObjectTypeLabel.self).subtracting(["none", "other"]) == declared)
  }

  @Test(.timeLimit(.minutes(1))) func operationsAreTheSpecsOperations() throws {
    #expect(raw(OperationLabel.self) == (try operationIDs()))
  }

  /// Every family of a node's series is in a row of the coordinator's metrics table.
  @Test(.timeLimit(.minutes(1))) func everyNodeFamilyIsDocumented() throws {
    let text = try String(contentsOf: repositoryFile("docs/operations.md"), encoding: .utf8)
    let rows = text.split(separator: "\n").filter { $0.hasPrefix("| `node_") }
    let nodeFamilies = MetricCatalog.all.filter { $0.name.hasPrefix("node_") }
    #expect(nodeFamilies.contains { $0.name == MetricCatalog.nodeClockRefusalsTotal.name })
    for family in nodeFamilies {
      #expect(rows.contains { $0.contains("`\(family.name)`") }, "\(family.name) is not in the metrics table")
    }
  }

  @Test(.timeLimit(.minutes(1))) func alertsAreTheDocumentedAlerts() throws {
    #expect(raw(AlertLabel.self) == (try documentedAlerts()))
  }

  /// Every family of the gateway links is in a row of the coordinator's metrics table, and the results of an exchange
  /// are the names the table gives.
  @Test(.timeLimit(.minutes(1))) func everyGatewayLinkFamilyIsDocumented() throws {
    let text = try String(contentsOf: repositoryFile("docs/operations.md"), encoding: .utf8)
    let rows = text.split(separator: "\n").filter { $0.hasPrefix("| `") }
    let families = [
      MetricCatalog.gatewayLinks, MetricCatalog.gatewayLinkSignInsTotal,
      MetricCatalog.gatewayLinkSignInRefusalsTotal, MetricCatalog.gatewayLinkClosesTotal,
      MetricCatalog.linkExchangesInFlight, MetricCatalog.linkExchangesTotal,
      MetricCatalog.linkLateAnswersTotal, MetricCatalog.linkQueuedBytes,
    ]
    for family in families {
      #expect(
        rows.contains { $0.hasPrefix("| `\(family.name)` |") }, "\(family.name) is not in the metrics table")
    }
    #expect(raw(LinkExchangeResult.self) == ["answered", "refused", "timed_out", "abandoned"])
  }

  @Test(.timeLimit(.minutes(1))) func linkClosesAreLabeledByTheirCodes() {
    #expect(raw(LinkCloseLabel.self) == Set(LinkCloseCode.allCases.map { String($0.rawValue) }))
  }

  /// The results of a routed frame are the names decided on #50, and a responder with no link to take a routed hello
  /// or frame is a reason of its own.
  @Test(.timeLimit(.minutes(1))) func routedFrameResultsAreTheDecidedNames() {
    #expect(Reason(token: "responder_unavailable") == .responderUnavailable)
    #expect(
      raw(RoutedFrameResult.self) == [
        "forwarded", "opened", "refused_rate", "refused_counter", "refused_unavailable", "refused_in_flight",
        "answer_lost",
      ])
  }
}

/// The alert tokens of `docs/operations.md`: the first column of each table whose header is `Alert`, and the rows
/// of the log tables whose level says `(alert)`.
func documentedAlerts() throws -> Set<String> {
  let text = try String(contentsOf: repositoryFile("docs/operations.md"), encoding: .utf8)
  var alerts: Set<String> = []
  var alertTable = false
  for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
    guard line.hasPrefix("|") else {
      alertTable = false
      continue
    }
    let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast().map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    guard let first = cells.first else { continue }
    if first == "Alert" {
      alertTable = true
      continue
    }
    if first == "Token" || first.hasPrefix("---") {
      if first == "Token" { alertTable = false }
      continue
    }
    let tokens = first.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces.union(["`"])) }
    if alertTable || (cells.count > 1 && cells[1].contains("(alert)")) { alerts.formUnion(tokens) }
  }
  return alerts
}

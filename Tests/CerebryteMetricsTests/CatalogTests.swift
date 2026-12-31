import CerebryteMetrics
import Foundation
import Testing

private func isValidName(_ name: String) -> Bool { name.wholeMatch(of: /[a-z][a-z0-9_]*/) != nil }

@Suite(.timeLimit(.minutes(1)))
struct CatalogTests {
  @Test(.timeLimit(.minutes(1))) func everyFamilyNameIsUnique() {
    let names = MetricCatalog.all.map(\.name)
    #expect(Set(names).count == names.count)
    #expect(Set(MetricCatalog.all.map(\.exportedName)).count == names.count)
  }

  @Test(.timeLimit(.minutes(1))) func everyNameAndLabelNameIsValid() {
    for family in MetricCatalog.all {
      #expect(isValidName(family.name), "\(family.name)")
      #expect(!family.name.hasPrefix("cerebryte_"), "\(family.name) carries the namespace twice")
      #expect(family.exportedName.hasPrefix("cerebryte_"))
      let labelNames = family.labels.map(\.name)
      #expect(Set(labelNames).count == labelNames.count, "\(family.name) repeats a label")
      for label in labelNames {
        #expect(isValidName(label), "\(family.name){\(label)}")
        #expect(
          !label.hasPrefix("__") && label != "le" && label != "quantile",
          "\(family.name){\(label)} is reserved")
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) func counterNamesEndInTotalAndNoOtherKindDoes() {
    for family in MetricCatalog.all {
      #expect(
        (family.kind == .counter) == family.name.hasSuffix("_total"), "\(family.name) is a \(family.kind)")
    }
  }

  @Test(.timeLimit(.minutes(1))) func aFamilysNameSaysItsUnit() {
    for family in MetricCatalog.all where family.unit != .none {
      #expect(
        family.name.contains("_\(family.unit.rawValue)"),
        "\(family.name) has the unit \(family.unit.rawValue)")
    }
    for family in MetricCatalog.all where family.unit == .none {
      for unit in ["seconds", "bytes", "millis"] {
        #expect(!family.name.hasSuffix("_\(unit)"), "\(family.name) names a unit it does not declare")
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) func everyFamilyHasOneLineOfHelp() {
    for family in MetricCatalog.all {
      #expect(!family.help.isEmpty && !family.help.contains("\n"), "\(family.name)")
    }
  }

  @Test(.timeLimit(.minutes(1))) func familyNamedFindsEachFamilyAndNoOther() {
    for family in MetricCatalog.all { #expect(MetricCatalog.family(named: family.name) == family) }
    #expect(MetricCatalog.family(named: "cerebryte_queue_jobs") == nil)
    #expect(MetricCatalog.family(named: "invented") == nil)
  }

  @Test(.timeLimit(.minutes(1))) func nodeIDsFollowTheRostersTokenRule() {
    #expect(MetricNodeID("node-1") != nil)
    #expect(MetricNodeID("Worker_1.a:b") != nil)
    #expect(MetricNodeID(String(repeating: "a", count: MetricNodeID.maximumLength)) != nil)
    #expect(MetricNodeID(String(repeating: "a", count: MetricNodeID.maximumLength + 1)) == nil)
    #expect(MetricNodeID.maximumLength == 255)
  }

  @Test(.timeLimit(.minutes(1))) func nodeIDsRefuseWhatIsNotPrintableASCIIWithoutSpaces() {
    let refused = [
      "", "other", "a b", " a", "a\n", "a\rb", "a\0b", "a\tb", "a\u{7F}",
      "a\u{2028}b", "a\u{2029}b", "a\u{202E}b", "a\u{200B}b", "a\u{E000}b", "a\u{0378}b",
      "caf\u{E9}", "cafe\u{301}",
      String(repeating: "\u{E9}", count: MetricNodeID.maximumLength / 2),
    ]
    for text in refused { #expect(MetricNodeID(text) == nil, "\(text.unicodeScalars.map(\.value))") }
  }

  @Test(.timeLimit(.minutes(1))) func aMultibyteIDAtTheByteLimitIsStillRefused() {
    let id = String(repeating: "a", count: MetricNodeID.maximumLength - 2) + "\u{E9}"
    #expect(id.utf8.count == MetricNodeID.maximumLength)
    #expect(MetricNodeID(id) == nil)
  }

  /// The reserved names of docs/operations.md, spelled without the namespace, and the family each maps to.
  /// `suite_in_use` is reserved there too but has no family until it is counted.
  private static let reservedNames = [
    "authz_roster_version", "authz_roster_age_seconds", "roster_epoch", "roster_chain_length",
    "roster_load_seconds", "roster_adoptions_total", "roster_rejections_total",
    "roster_checkpoint_rejections_total", "roster_delivered_total", "roster_delivery_bytes",
    "queue_roster_changed_total",
    "worker_system_reserve_bytes", "worker_memory_pressure_events_total", "worker_swap_used_bytes",
    "worker_requests_resent_total", "worker_sessions_opened_total", "worker_session_reopens_total",
    "prekey_age_seconds", "prekey_publications_total", "prekeys_held", "sealed_payload_rejects_total",
    "seal_recipients", "queue_jobs_without_recipient", "directory_requests_total",
    "sealing_checks_failed_total",
    "handshakes_total", "handshake_seconds", "sessions_active", "envelope_rejects_total",
    "replay_rejects_total", "authz_decisions_total",
    "enrollment_attempts_total", "enrollment_pending",
    "clock_state", "clock_high_water_timestamp_seconds", "clock_behind_seconds", "clock_events_total",
    "clock_work_refused_total", "clock_offset_seconds", "model_refusals_total", "model_replies_evicted_total",
    "model_budget_refusals_total", "model_settlements_total", "model_charged_microusd_total",
    "model_released_microusd_total", "model_tokens_total", "model_fleet_month_charged_microusd",
    "model_fleet_month_budget_microusd", "model_unpriced_replies_total", "model_usage_pruned_total",
    "model_usage_journal_rows", "model_usage_reads_total",
    "model_link_up", "model_link_dials_total", "model_link_sign_in_refusals_total", "model_link_closes_total",
    "model_link_exchanges_in_flight", "model_link_exchanges_total", "model_link_exchange_refusals_total",
    "model_link_ends_sent_total", "model_link_ends_received_total", "model_link_unknown_session_ends_total",
    "model_link_echoes_coalesced_total", "model_link_sign_in_refused_firing",
  ]

  @Test(.timeLimit(.minutes(1))) func everyReservedNameOfTheOperationsGuideHasAFamily() throws {
    let guide = try String(contentsOf: Self.operationsGuide, encoding: .utf8)
    for name in Self.reservedNames {
      #expect(guide.contains("`\(name)"), "\(name) is not in docs/operations.md")
      #expect(MetricCatalog.family(named: name) != nil, "\(name) has no family")
    }
  }

  @Test(.timeLimit(.minutes(1))) func theReservedLabelsMatchTheGuide() throws {
    let expected: [String: [String]] = [
      "authz_decisions_total": ["verifier", "permission", "result", "reason"],
      "roster_adoptions_total": ["source"],
      "roster_rejections_total": ["source", "reason"],
      "roster_checkpoint_rejections_total": ["source", "reason"],
      "queue_roster_changed_total": ["object_type"],
      "worker_memory_pressure_events_total": ["level"],
      "worker_requests_resent_total": ["object_type", "reason"],
      "prekey_age_seconds": ["node"],
      "prekey_publications_total": ["result", "reason"],
      "sealed_payload_rejects_total": ["verifier", "reason"],
      "directory_requests_total": ["result"],
      "sealing_checks_failed_total": ["check"],
      "handshakes_total": ["result"],
      "envelope_rejects_total": ["reason"],
      "enrollment_attempts_total": ["result"],
      "authz_roster_version": ["verifier"],
      "authz_roster_age_seconds": ["verifier"],
      "clock_state": ["state"],
      "clock_events_total": ["event"],
      "clock_work_refused_total": ["operation"],
      "worker_sessions_opened_total": ["session", "result"],
      "worker_session_reopens_total": ["session", "reason"],
      "model_refusals_total": ["reason"],
      // No identity, nor anything else a request carries: no route and no model either.
      "model_replies_evicted_total": [],
      "model_budget_refusals_total": ["budget"],
      "model_settlements_total": ["basis"],
      "model_charged_microusd_total": ["basis"],
      "model_released_microusd_total": [],
      "model_tokens_total": ["kind"],
      "model_fleet_month_charged_microusd": [],
      "model_fleet_month_budget_microusd": [],
      "model_unpriced_replies_total": [],
      "model_usage_pruned_total": [],
      "model_usage_journal_rows": [],
      "model_usage_reads_total": ["result"],
      // The gateway's link: no identity, the gateway's own or any other, and no session either.
      "model_link_up": [],
      "model_link_dials_total": ["result"],
      "model_link_sign_in_refusals_total": ["reason"],
      "model_link_closes_total": ["code", "sent_by"],
      "model_link_exchanges_in_flight": [],
      "model_link_exchanges_total": ["kind", "result"],
      "model_link_exchange_refusals_total": ["reason"],
      "model_link_ends_sent_total": ["reason"],
      "model_link_ends_received_total": ["reason"],
      "model_link_unknown_session_ends_total": [],
      "model_link_echoes_coalesced_total": [],
      "model_link_sign_in_refused_firing": [],
    ]
    for (name, labels) in expected {
      #expect(MetricCatalog.family(named: name)?.labels.map(\.name) == labels, "\(name)")
    }
    // The gateway's refusals take the closed reason enum's values, as every other reason label does.
    #expect(MetricCatalog.modelRefusalsTotal.labels == MetricCatalog.envelopeRejectsTotal.labels)
    // The gateway's budgets, bases and usage reads' results take their own closed enums' values, each the gateway's
    // own.
    #expect(BudgetLabel.allCases.map(\.rawValue) == ["device_day", "device_month", "fleet_month"])
    #expect(SettlementBasisLabel.allCases.map(\.rawValue) == ["usage", "reservation", "none"])
    #expect(
      UsageReadResult.allCases.map(\.rawValue) == [
        "served", "denied", "invalid", "rate_limited", "unavailable", "roster_stale",
      ])
    // The link's sign-in refusals take the closed reason enum's values, as the coordinator's count of them does.
    #expect(
      MetricCatalog.modelLinkSignInRefusalsTotal.labels == MetricCatalog.gatewayLinkSignInRefusalsTotal.labels
    )
    #expect(
      ModelLinkDialResult.allCases.map(\.rawValue) == [
        "signed_in", "refused", "unanswered", "unreachable", "not_upgraded", "subprotocol_mismatch",
        "signing_failed",
      ])
    #expect(
      ModelLinkCloseCodeLabel.allCases.map(\.rawValue) == [
        "1000", "1001", "1002", "1003", "1007", "1008", "1009", "1011", "1012", "1013", "1014", "other",
        "none",
      ])
    #expect(LinkSideLabel.allCases.map(\.rawValue) == ["dialer", "listener"])
    #expect(LinkExchangeKindLabel.allCases.map(\.rawValue) == ["hello", "frame"])
    #expect(ModelLinkExchangeResult.allCases.map(\.rawValue) == ["answered", "abandoned", "ended"])
    #expect(ModelLinkExchangeRefusal.allCases.map(\.rawValue) == ["full", "unknown_origin"])
  }

  @Test(.timeLimit(.minutes(1))) func theMetricsPlanFamiliesAreAllThere() {
    let planned = [
      "queue_jobs", "queue_transitions_total", "queue_rejections_total", "queue_oldest_wait_seconds",
      "nodes", "node_heartbeat_age_seconds", "node_offers_lapsed_total", "node_over_capacity_total",
      "node_exclusions_total", "node_protocol_violations_total", "node_capacity_memory_bytes",
      "node_capacity_cpu_millis", "alerts_total", "alert_last_raised_timestamp_seconds",
      "worker_offers_total", "worker_verification_failures_total", "worker_outbox_results",
      "worker_outbox_retries_total", "worker_restart_recoveries_total", "worker_attempts_running",
      "worker_capacity_memory_bytes", "worker_capacity_cpu_millis", "worker_coordinator_unanswered_seconds",
      "start_time_seconds", "build_info", "metrics_series", "metrics_series_dropped_total",
    ]
    for name in planned { #expect(MetricCatalog.family(named: name) != nil, "\(name)") }
  }

  private static var operationsGuide: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("docs/operations.md")
  }
}

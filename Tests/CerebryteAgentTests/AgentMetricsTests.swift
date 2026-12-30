import CerebryteAgent
import CerebryteMetrics
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func approvalsCountedByDecision() async throws {
  let list = ToolCall(id: "l", name: "listJobs", input: .object(["job_id": .string("j1")]))
  let provider = ScriptedProvider(turns: [calling(list, cancelCall), done])
  let registry = clientRegistry()
  let conversation = try conversation(
    provider, approver: RecordingApprover(.decline),
    extraTools: [tool("listJobs", .read, CountingHandler())], metrics: AgentMetrics(registry: registry))

  _ = await events(of: conversation.send("go"))

  #expect(
    values("tui_approvals_total", in: registry) == [
      ["tool": "cancel_job", "decision": "declined"]: 1,
      ["tool": "list_jobs", "decision": "auto_allowed"]: 1,
    ])
  #expect(
    values("tui_tool_calls_total", in: registry) == [
      ["tool": "cancel_job", "outcome": "declined"]: 1,
      ["tool": "list_jobs", "outcome": "ok"]: 1,
    ])
  // Only a tool that ran has a duration.
  #expect(counts("tui_tool_call_seconds", in: registry) == [["tool": "list_jobs"]: 1])
  #expect(values("tui_turns_total", in: registry) == [["outcome": "completed"]: 1])
}

@Test(.timeLimit(.minutes(1))) func unknownToolNameCountsAsOther() async throws {
  let unknown = ToolCall(id: "u", name: "rm -rf", input: .object([:]))
  let provider = ScriptedProvider(turns: [calling(unknown), done])
  let registry = clientRegistry()
  let conversation = try conversation(provider, metrics: AgentMetrics(registry: registry))

  _ = await events(of: conversation.send("go"))

  #expect(
    values("tui_tool_calls_total", in: registry) == [["tool": "other", "outcome": "invalid_input"]: 1])
  #expect(values("metrics_series_dropped_total", in: registry).isEmpty)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("fleetHealth", "fleet_health"), ("listNodes", "list_nodes"), ("nodeReport", "node_report"),
    ("listJobs", "list_jobs"), ("getJob", "get_job"), ("getPolicy", "get_policy"),
    ("submitDiagnostic", "submit_diagnostic"), ("cancelJob", "cancel_job"), ("get_job", "other"),
  ])
func toolNamesBecomeLabels(name: String, label: String) {
  let registry = clientRegistry()

  AgentMetrics(registry: registry).toolCall(tool: name, outcome: .ok, seconds: nil)

  #expect(values("tui_tool_calls_total", in: registry) == [["tool": label, "outcome": "ok"]: 1])
}

@Test(.timeLimit(.minutes(1))) func modelRequestsAndTokensAreCountedByTheRouteThatAnswered() async throws {
  let first = ScriptedProvider(turns: [[]], failAfter: [0: (0, .unreachable)])
  let second = ScriptedProvider(turns: [
    [
      .usage(Usage(input: 10, output: 0, cacheRead: 3, cacheWrite: 2)),
      .usage(Usage(input: 0, output: 5, cacheRead: 0, cacheWrite: 0)), .stop(.endTurn),
    ]
  ])
  let registry = clientRegistry()
  let conversation = try routed(
    ["default": first, "quick": second], metrics: AgentMetrics(registry: registry))

  _ = await events(of: conversation.send("go"))

  #expect(
    values("tui_model_requests_total", in: registry) == [
      ["route": "default", "provider": "other", "outcome": "fallback"]: 1,
      ["route": "quick", "provider": "other", "outcome": "completed"]: 1,
    ])
  #expect(
    counts("tui_model_request_seconds", in: registry) == [["route": "default"]: 1, ["route": "quick"]: 1])
  #expect(
    values("tui_tokens_total", in: registry) == [
      ["route": "quick", "kind": "input"]: 10, ["route": "quick", "kind": "output"]: 5,
      ["route": "quick", "kind": "cache_read"]: 3, ["route": "quick", "kind": "cache_write"]: 2,
    ])
  #expect(values("tui_provider_errors_total", in: registry).isEmpty)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (ProviderError.unauthorized, "unauthorized"), (.badRequest("secret"), "bad_request"),
    (.streamEnded, "stream_ended"),
    (.budgetExhausted(budget: "device_day", resetsAt: Date(timeIntervalSince1970: 0)), "budget_exhausted"),
    (.outcomeUnknown, "outcome_unknown"),
  ])
func aFailedRequestCountsItsError(error: ProviderError, reason: String) async throws {
  let provider = ScriptedProvider(turns: [[]], failAfter: [0: (0, error)])
  let registry = clientRegistry()
  let conversation = try routed(["mine": provider], metrics: AgentMetrics(registry: registry))

  _ = await events(of: conversation.send("go"))

  #expect(
    values("tui_model_requests_total", in: registry)
      == [["route": "other", "provider": "other", "outcome": "failed"]: 1])
  #expect(values("tui_provider_errors_total", in: registry) == [["provider": "other", "reason": reason]: 1])
  #expect(values("tui_turns_total", in: registry) == [["outcome": "failed"]: 1])
}

@Test(.timeLimit(.minutes(1))) func aRefusalCountsAsRefused() async throws {
  let provider = ScriptedProvider(turns: [[.stop(.refusal(category: "cyber"))]])
  let registry = clientRegistry()
  let conversation = try conversation(provider, metrics: AgentMetrics(registry: registry))

  _ = await events(of: conversation.send("go"))

  #expect(values("tui_model_requests_total", in: registry).keys.map { $0["outcome"] } == ["refused"])
  #expect(values("tui_turns_total", in: registry) == [["outcome": "refused"]: 1])
}

@Test(.timeLimit(.minutes(1))) func summaryListsTheClientsSeriesOnly() {
  let registry = clientRegistry()
  let metrics = AgentMetrics(registry: registry)
  #expect(metrics.summary().isEmpty)

  metrics.turn(.limitReached)
  metrics.toolCall(tool: "getJob", outcome: .outcomeUnknown, seconds: 0.5)
  metrics.alert(.tuiAuditWriteFailed)

  let lines = metrics.summary()

  let raised = "alert_last_raised_timestamp_seconds{alert=tui_audit_write_failed} "
  #expect(lines.first?.hasPrefix(raised) == true)
  // The time itself, in Unix seconds, not a count.
  #expect(lines.first.flatMap { Double($0.dropFirst(raised.count)) }.map { $0 > 1e9 && $0 < 1e11 } == true)
  #expect(
    Array(lines.dropFirst()) == [
      "alerts_total{alert=tui_audit_write_failed} 1",
      "tui_tool_call_seconds{tool=get_job} count=1 sum=0.5",
      "tui_tool_calls_total{outcome=outcome_unknown,tool=get_job} 1",
      "tui_turns_total{outcome=limit_reached} 1",
    ])
}

private func clientRegistry() -> MetricRegistry {
  MetricRegistry(role: .client, nodeID: nil, startedAt: 0)
}

/// A conversation on the first of `providers` by name, falling back to the next.
private func routed(_ providers: [String: ScriptedProvider], metrics: AgentMetrics) throws -> Conversation {
  let names = providers.keys.sorted()
  let routes = names.enumerated().map { index, name in
    Route(
      name: name, provider: name, model: "m", effort: "low",
      fallback: index + 1 < names.count ? names[index + 1] : nil)
  }
  let config = RoutingConfig(
    routes: Dictionary(uniqueKeysWithValues: routes.map { ($0.name, $0) }),
    use: ["conversation": names[0]])
  return try Conversation(
    system: "system", tools: [], router: try Router(config: config, providers: providers),
    permissions: PermissionEngine(rules: []), approver: RecordingApprover(.decline), metrics: metrics)
}

func samples(_ name: String, in registry: MetricRegistry) -> [MetricsSnapshot.Sample] {
  registry.snapshot(collectedAt: 0).families.first { $0.name == "cerebryte_" + name }?.samples ?? []
}

func values(_ name: String, in registry: MetricRegistry) -> [[String: String]: Double] {
  Dictionary(uniqueKeysWithValues: samples(name, in: registry).map { ($0.labels, $0.value ?? -1) })
}

private func counts(_ name: String, in registry: MetricRegistry) -> [[String: String]: UInt64] {
  Dictionary(uniqueKeysWithValues: samples(name, in: registry).map { ($0.labels, $0.count ?? 0) })
}

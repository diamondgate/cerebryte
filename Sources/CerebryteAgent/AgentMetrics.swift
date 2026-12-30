import CerebryteMetrics
import Foundation

/// Records what a conversational client does, in a registry of its own process (docs/spec/metrics.md). Names
/// from outside (routes, providers, tools) become the label of the same thing, or `other`.
public final class AgentMetrics: Sendable {
  private let registry: MetricRegistry

  public init(registry: MetricRegistry) {
    self.registry = registry
  }

  public func modelRequest(route: String, provider: String, outcome: ModelOutcomeLabel, seconds: Double) {
    let routeLabel = LabelValue(RouteLabel(route: route))
    registry.increment(
      MetricCatalog.tuiModelRequestsTotal,
      labels: [routeLabel, LabelValue(ProviderLabel(provider: provider)), LabelValue(outcome)])
    registry.observe(MetricCatalog.tuiModelRequestSeconds, seconds: seconds, labels: [routeLabel])
  }

  /// Adds the counts of one report of `usage` by the provider of `route`.
  public func tokens(route: String, usage: Usage) {
    let counts: [(TokenKindLabel, Int)] = [
      (.input, usage.input), (.output, usage.output), (.cacheRead, usage.cacheRead),
      (.cacheWrite, usage.cacheWrite),
    ]
    for (kind, count) in counts {
      registry.increment(
        MetricCatalog.tuiTokensTotal, by: UInt64(clamping: count),
        labels: [LabelValue(RouteLabel(route: route)), LabelValue(kind)])
    }
  }

  /// `seconds` is how long the tool ran, nil for a call that did not run one.
  public func toolCall(tool: String, outcome: ToolOutcomeLabel, seconds: Double?) {
    let toolLabel = LabelValue(ToolLabel(tool: tool))
    registry.increment(MetricCatalog.tuiToolCallsTotal, labels: [toolLabel, LabelValue(outcome)])
    if let seconds {
      registry.observe(MetricCatalog.tuiToolCallSeconds, seconds: seconds, labels: [toolLabel])
    }
  }

  public func approval(tool: String, decision: ApprovalDecisionLabel) {
    registry.increment(
      MetricCatalog.tuiApprovalsTotal, labels: [LabelValue(ToolLabel(tool: tool)), LabelValue(decision)])
  }

  public func turn(_ outcome: TurnOutcome) {
    registry.increment(MetricCatalog.tuiTurnsTotal, labels: [LabelValue(TurnOutcomeLabel(outcome))])
  }

  public func providerError(provider: String, reason: ProviderErrorLabel) {
    registry.increment(
      MetricCatalog.tuiProviderErrorsTotal,
      labels: [LabelValue(ProviderLabel(provider: provider)), LabelValue(reason)])
  }

  public func auditWriteFailure(line: AuditLineLabel) {
    registry.increment(MetricCatalog.tuiAuditWriteFailuresTotal, labels: [LabelValue(line)])
  }

  /// Counts an alert as the coordinator's sink does; whoever raises it logs it.
  public func alert(_ alert: AlertLabel) {
    registry.increment(MetricCatalog.alertsTotal, labels: [LabelValue(alert)])
    registry.set(
      MetricCatalog.alertLastRaisedTimestampSeconds, to: Date().timeIntervalSince1970,
      labels: [LabelValue(alert)])
  }

  /// One line for each of the client's series and of its alerts', for the operator to read.
  public func summary() -> [String] {
    let alerts = [MetricCatalog.alertsTotal, MetricCatalog.alertLastRaisedTimestampSeconds].map(
      \.exportedName)
    let families = registry.snapshot(collectedAt: 0).families.filter {
      $0.name.hasPrefix(MetricFamily.namespace + "tui_") || alerts.contains($0.name)
    }
    return families.flatMap { family in
      family.samples.map { sample in
        let name = family.name.dropFirst(MetricFamily.namespace.count)
        let labels = sample.labels.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        let value =
          if let count = sample.count, let sum = sample.sum {
            "count=\(count) sum=\(sum)"
          } else {
            Self.number(sample.value ?? 0)
          }
        return "\(name){\(labels.joined(separator: ","))} \(value)"
      }
    }
  }

  /// A counter without a fraction, and a time with its own.
  private static func number(_ value: Double) -> String {
    Int(exactly: value).map(String.init) ?? String(value)
  }
}

extension RouteLabel {
  fileprivate init(route: String) { self = RouteLabel(rawValue: route) ?? .other }
}

extension ProviderLabel {
  fileprivate init(provider: String) { self = ProviderLabel(rawValue: provider) ?? .other }
}

extension ToolLabel {
  fileprivate init(tool: String) {
    self =
      switch tool {
      case "fleetHealth": .fleetHealth
      case "listNodes": .listNodes
      case "nodeReport": .nodeReport
      case "listJobs": .listJobs
      case "getJob": .getJob
      case "getPolicy": .getPolicy
      case "submitDiagnostic": .submitDiagnostic
      case "cancelJob": .cancelJob
      default: .other
      }
  }
}

extension TurnOutcomeLabel {
  fileprivate init(_ outcome: TurnOutcome) {
    self =
      switch outcome {
      case .completed: .completed
      case .interrupted: .interrupted
      case .limitReached: .limitReached
      case .refused: .refused
      case .failed: .failed
      }
  }
}

extension ModelOutcomeLabel {
  /// The outcome of a request whose response stopped for `reason`.
  init(_ reason: StopReason) {
    self =
      switch reason {
      case .refusal: .refused
      case .schemaFailure: .failed
      case .endTurn, .toolUse, .maxTokens, .pauseTurn: .completed
      }
  }
}

extension ProviderErrorLabel {
  package init(_ error: any Error) {
    self =
      switch error as? ProviderError {
      case .unreachable: .unreachable
      case .unauthorized: .unauthorized
      case .rateLimited: .rateLimited
      case .overloaded: .overloaded
      case .badRequest: .badRequest
      case .noCredential: .noCredential
      case .streamEnded: .streamEnded
      case .budgetExhausted: .budgetExhausted
      case .outcomeUnknown: .outcomeUnknown
      case nil: .other
      }
  }
}

extension Duration {
  var inSeconds: Double {
    Double(components.seconds) + Double(components.attoseconds) / 1e18
  }
}

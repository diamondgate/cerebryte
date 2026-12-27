/// A dimension a grant's scope can restrict (docs/spec/roster.md, "Tiers, roles and grants").
public enum ScopeDimension: String, CaseIterable, Hashable, Sendable {
  case jobClasses = "job_classes"
  case tiers
  case nodeLabels = "node_labels"
  case repos, templates, endpoints
  case modelRoutes = "model_routes"
  case own
}

/// The condition a permission needs whatever the roster says: its floor. A roster can add to it, never remove
/// it.
public enum PermissionFloor: Hashable, Sendable {
  case condition(GrantCondition)
  /// Set by the ceremony level of each tier the request names.
  case byTier(TierFloor)
}

/// What a request needs for each ceremony level of a tier it names. Compiled in per permission: the roster sets
/// each tier's level, never what a level requires. A request naming several tiers needs all their requirements,
/// the strictest of them; one naming none needs nothing.
public struct TierFloor: Hashable, Sendable {
  let auto: FloorRequirement
  let touch: FloorRequirement
  let template: FloorRequirement
  let deploy: FloorRequirement

  package func requirement(for ceremony: CeremonyLevel) -> FloorRequirement {
    switch ceremony {
    case .auto: auto
    case .touch: touch
    case .template: template
    case .deploy: deploy
    }
  }
}

/// One thing a floor can require.
public enum FloorRequirement: Hashable, Sendable {
  case condition(GrantCondition)
  /// Never met by a direct request: only a template may use the tier (`template_required`).
  case template
}

/// The identities a permission may be bound to (docs/spec/grants.md, "Catalog"), checked when the roster is loaded.
public enum BindingClass: Hashable, Sendable {
  case anyone
  /// Only `node` identities, and only with the condition `none`: nodes act unattended.
  case nodesOnly
  /// Only `operator-device` and `client-device` identities: the devices people hold.
  case devicesOnly

  /// Whether a role holding a permission of this class may be bound to an identity of `kind`.
  public func allows(_ kind: IdentityKind) -> Bool {
    switch self {
    case .anyone: true
    case .nodesOnly: kind == .node
    case .devicesOnly: kind == .operatorDevice || kind == .clientDevice
    }
  }
}

/// A permission verifiers check, with what the catalog allows for it (docs/permissions.md). The set is closed:
/// operations ask only for these, and a roster grant naming any other permission never matches.
public struct Permission: Hashable, Sendable {
  public let name: String
  /// The dimensions a grant of this permission may restrict.
  public let scopes: Set<ScopeDimension>
  public let floor: PermissionFloor
  public let boundTo: BindingClass

  private init(
    _ name: String, scopes: Set<ScopeDimension> = [], floor: PermissionFloor = .condition(.none),
    boundTo: BindingClass = .anyone
  ) {
    self.name = name
    self.scopes = scopes
    self.floor = floor
    self.boundTo = boundTo
  }

  /// A touch for a `touch` tier; `template` and `deploy` tiers only through a template.
  public static let jobsSubmit = Permission(
    "jobs.submit", scopes: [.jobClasses, .tiers, .nodeLabels, .repos],
    floor: .byTier(
      TierFloor(auto: .condition(.none), touch: .condition(.device), template: .template, deploy: .template)))
  public static let jobsStatusRead = Permission("jobs.status.read", scopes: [.jobClasses, .own])
  public static let jobsCancel = Permission("jobs.cancel", scopes: [.jobClasses, .own])
  public static let nodeJobsRun = Permission(
    "node.jobs.run", scopes: [.jobClasses, .nodeLabels], boundTo: .nodesOnly)
  public static let nodeHeartbeat = Permission("node.heartbeat", boundTo: .nodesOnly)
  public static let nodeResultsReport = Permission("node.results.report", boundTo: .nodesOnly)
  /// Carrying ciphertext between parties, which only the coordinator does. It satisfies no operation and no other
  /// permission: a session's handshake checks the responder holds it, by name.
  public static let nodeRoute = Permission("node.route", boundTo: .nodesOnly)
  /// Tuning the queue within the roster's bounds: a touch on the signing device.
  public static let scheduleTuningWrite = Permission("schedule.tuning.write", floor: .condition(.device))
  public static let policyRead = Permission("policy.read")
  /// Reading the rosters and the nodes' prekeys, to verify the roster and seal job payloads.
  public static let rosterRead = Permission("roster.read")
  /// Reading a process's metrics inside a session. A session's read carries no evidence, so its floor is none.
  public static let metricsRead = Permission("metrics.read")
  /// Sending a model request to a gateway, on the routes a grant names. Only a device people hold sends one.
  public static let modelInvoke = Permission("model.invoke", scopes: [.modelRoutes], boundTo: .devicesOnly)
  /// Answering model requests as a gateway. Like `node.route`, it satisfies no operation and no other permission: a
  /// client checks that the gateway it opens a session to holds it, by name.
  public static let nodeModelServe = Permission("node.model.serve", boundTo: .nodesOnly)
  /// Reading what model requests used.
  public static let modelUsageRead = Permission("model.usage.read", scopes: [.own])

  /// Every permission in the catalog. The API's permission registry lists exactly these, plus `public`.
  public static let catalog: [Permission] = [
    .jobsSubmit, .jobsStatusRead, .jobsCancel, .nodeJobsRun, .nodeHeartbeat, .nodeResultsReport, .nodeRoute,
    .scheduleTuningWrite, .policyRead, .rosterRead, .metricsRead, .modelInvoke, .nodeModelServe,
    .modelUsageRead,
  ]

  /// The catalog's permissions that may be bound only to a console: those whose floor is the console
  /// condition. Neither the coordinator nor a worker evaluates one; the vault, which signs every roster, does.
  public static var consoleOnly: Set<String> {
    Set(catalog.filter { $0.floor == .condition(.console) }.map(\.name))
  }

  static func named(_ name: String) -> Permission? { catalog.first { $0.name == name } }
}

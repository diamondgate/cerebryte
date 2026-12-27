import CerebryteProtocol
import Foundation
import Testing
import Yams

/// Guards the rule that every operation declares its required permission
/// (docs/permissions.md, `x-cerebryte-authz`).
@Suite(.timeLimit(.minutes(1)))
struct AuthzGuardTests {
  static let httpMethods: Set<String> = ["get", "put", "post", "delete", "patch", "head", "options", "trace"]
  static let requiredKeys: Set<String> = [
    "permission", "scopes", "condition", "verifiers", "transport", "audit", "enforced", "session",
  ]
  /// Levels short of `full` an operation may declare while a verifier it lists does not evaluate its grants yet,
  /// each naming the issue that completes it. The spec's description defines `coordinator-grants` and
  /// `kind-gates-only` for such an operation; none is allowed today.
  static let partialEnforcementLevels: Set<String> = []
  static let conditions: Set<String> = ["none", "device", "vault", "console", "by-tier"]
  static let transports: Set<String> = ["any", "vault-local", "direct"]
  /// How an operation travels in an encrypted session (docs/spec/session.md, "Use").
  static let sessionUses: Set<String> = ["required", "optional", "never"]
  /// Operations allowed to be unauthenticated. Keep this list short and reviewed: the liveness check, and the
  /// enrollment operations a device makes before it holds a key the fleet knows, whose answers check themselves.
  static let publicOperations: Set<String> = [
    "getHealth", "getEnrollmentAuthority", "submitEnrollmentRequest", "getEnrollmentResponse",
    "getSessionResponder",
  ]
  /// Operations whose authority is the signed object's own signature rule (docs/spec/roster.md,
  /// docs/spec/enrollment.md), not a grant.
  static let rosterSignerOperations: Set<String> = [
    "publishRoster", "publishRosterCheckpoint", "publishEnrollmentPrekey", "openEnrollmentToken",
    "listPendingEnrollmentRequests", "storeEnrollmentResponse", "publishClockReset", "publishRelayAdmission",
  ]
  /// The enrollment authority's request for the requests waiting is answered at once, so it is a POST, as reading
  /// the directory is; every other roster-signer operation publishes, and is a PUT.
  static let rosterSignerReads: Set<String> = ["listPendingEnrollmentRequests"]
  /// Enrollment is never offered through a relay (docs/spec/enrollment.md, "Routing").
  static let enrollmentOperations: Set<String> = [
    "getEnrollmentAuthority", "publishEnrollmentPrekey", "openEnrollmentToken", "submitEnrollmentRequest",
    "listPendingEnrollmentRequests", "storeEnrollmentResponse", "getEnrollmentResponse",
  ]
  /// The state-changing operations whose body is not a signed object, with their media type and permission: a
  /// device's enrollment request, sealed to the authority, sent before the device holds a key the fleet knows; and a
  /// session's frame, sealed in the session, whose request is checked as its own operation.
  static let unsignedStateChangingOperations: [String: (mediaType: String, permission: String)] = [
    "submitEnrollmentRequest": ("application/vnd.cerebryte.enrollment-request", "public"),
    "exchangeSessionFrame": ("application/vnd.cerebryte.session-frame", "session-peer"),
  ]
  /// The session operations (docs/spec/session.md): the responder's hint, the handshake and the frames.
  static let sessionOperations: Set<String> = ["getSessionResponder", "openSession", "exchangeSessionFrame"]
  /// The long-poll: a signed request, which travels in a session only, its wait holding the session's one exchange.
  static let longPollOperations: Set<String> = ["claimJob"]
  /// The five signed operations answered outside a session as well as inside one (docs/spec/session.md, "Use"): the
  /// directory read, which a client needs before it can check a handshake, and the authority's publications, whose
  /// signer holds no session. A sixth is a decision, never an edit of the spec alone.
  static let answeredOutsideSessions: Set<String> = [
    "readDirectory", "publishRoster", "publishRosterCheckpoint", "publishClockReset", "publishRelayAdmission",
  ]
  /// The relay admission record says whom the relay admits, so the relay never carries it (docs/spec/relay.md,
  /// "Admission").
  static let relayAdmissionOperations: Set<String> = ["publishRelayAdmission"]
  /// Operations any active node may make on its own signature for itself alone (docs/spec/sealed-box.md).
  static let prekeySignerOperations: Set<String> = ["publishPrekey"]
  /// Registry values that are not catalog permissions.
  static let reservedPermissions: Set<String> = [
    "public", "roster-signers", "prekey-signers", "handshake-signers", "session-peer",
  ]
  /// Parties that act on a request (docs/permissions.md); clients route by this list.
  static let verifiers: Set<String> = ["coordinator", "worker", "vault", "session-proxy"]
  /// State-changing requests are individually signed (docs/protocol.md), whatever the transport.
  static let signedObjectMediaType = "application/vnd.cerebryte.signed-object"
  static let stateChangingMethods: Set<String> = ["put", "post", "delete", "patch"]

  struct Operation {
    let id: String
    let path: String
    let method: String
    let authz: [String: Any]?
    let requestMediaTypes: Set<String>?
  }

  /// An API document's permission registry and its operations.
  struct Document {
    let registry: Set<String>
    let operations: [Operation]
    /// Each operation's responses by status, as written.
    let responses: [String: [String: Any]]
  }

  let registry: Set<String>
  let operations: [Operation]

  init() throws {
    let document = try Self.load("Sources/CerebryteAPI/openapi.yaml")
    registry = document.registry
    operations = document.operations
  }

  /// The API document at `path`, relative to the repository.
  static func load(_ path: String) throws -> Document {
    let specURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(path)
    let spec = try #require(
      try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
    let registry = Set(try #require(spec["x-cerebryte-permissions"] as? [String]))
    let paths = try #require(spec["paths"] as? [String: [String: Any]])
    let components = spec["components"] as? [String: Any]
    let requestBodies = components?["requestBodies"] as? [String: [String: Any]] ?? [:]
    var operations: [Operation] = []
    var responses: [String: [String: Any]] = [:]
    for (path, item) in paths {
      for (method, value) in item {
        guard httpMethods.contains(method), let op = value as? [String: Any] else { continue }
        let id = op["operationId"] as? String ?? "?"
        operations.append(
          Operation(
            id: id, path: path, method: method, authz: op["x-cerebryte-authz"] as? [String: Any],
            requestMediaTypes: mediaTypes(of: op["requestBody"], resolvingIn: requestBodies)))
        responses[id] = op["responses"] as? [String: Any] ?? [:]
      }
    }
    return Document(registry: registry, operations: operations, responses: responses)
  }

  /// The request body's media types, following a `#/components/requestBodies/` reference.
  static func mediaTypes(of body: Any?, resolvingIn requestBodies: [String: [String: Any]]) -> Set<String>? {
    guard var body = body as? [String: Any] else { return nil }
    if let reference = body["$ref"] as? String {
      body = requestBodies[String(reference.split(separator: "/").last ?? "")] ?? [:]
    }
    return Set((body["content"] as? [String: Any] ?? [:]).keys)
  }

  /// The scope dimensions a roster grant can carry, read from the roster model itself.
  static func grantScopeDimensions() throws -> Set<String> {
    let every = GrantScope(
      jobClasses: ["x"], tiers: ["x"], nodeLabels: ["x"], repos: ["x"], templates: ["x"], endpoints: ["x"],
      own: true)
    let encoded = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(every))
    return Set(try #require(encoded as? [String: Any]).keys)
  }

  @Test(.timeLimit(.minutes(1))) func specHasOperations() {
    #expect(!operations.isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func everyOperationDeclaresAuthz() throws {
    for op in operations {
      let authz = try #require(op.authz, "\(op.id) has no x-cerebryte-authz")
      #expect(Set(authz.keys).isSuperset(of: Self.requiredKeys), "\(op.id) is missing authz keys")
    }
  }

  @Test(.timeLimit(.minutes(1))) func permissionsAreRegistered() {
    for op in operations {
      let permission = op.authz?["permission"] as? String ?? ""
      #expect(registry.contains(permission), "\(op.id) names unregistered permission \(permission)")
      let also = op.authz?["also_requires"] as? [String] ?? []
      #expect(Set(also).isSubset(of: registry), "\(op.id) also requires unregistered permissions \(also)")
    }
  }

  /// A heartbeat that lists a standing offer starts it, which is what `node.jobs.run` permits.
  @Test(.timeLimit(.minutes(1))) func aHeartbeatDeclaresThatItCanStartAnAttempt() throws {
    let heartbeat = try #require(operations.first { $0.id == "reportHeartbeat" })
    #expect(heartbeat.authz?["also_requires"] as? [String] == ["node.jobs.run"])
  }

  /// `node.route` carries ciphertext and `node.model.serve` answers model requests, and neither authorizes anything
  /// (docs/permissions.md): no operation is allowed because of who routed or served it, so none names either.
  @Test(.timeLimit(.minutes(1))) func noOperationRestsOnRoutingOrServing() {
    for op in operations {
      for permission in ["node.route", "node.model.serve"] {
        #expect(op.authz?["permission"] as? String != permission, "\(op.id) rests on \(permission)")
        let also = op.authz?["also_requires"] as? [String] ?? []
        #expect(!also.contains(permission), "\(op.id) also requires \(permission)")
      }
    }
  }

  /// The permissions verifiers evaluate are compiled in; the registry must name exactly those.
  @Test(.timeLimit(.minutes(1))) func theRegistryIsTheCompiledCatalog() {
    #expect(registry == Self.reservedPermissions.union(Permission.catalog.map(\.name)))
  }

  /// What an operation declares is what its permission's catalog entry enforces.
  @Test(.timeLimit(.minutes(1))) func operationsDeclareTheirPermissionsCatalogEntry() throws {
    for op in operations where !Self.reservedPermissions.contains(op.authz?["permission"] as? String ?? "") {
      let name = op.authz?["permission"] as? String
      let permission = try #require(Permission.catalog.first { $0.name == name }, "\(op.id)")
      let scopes = try #require(op.authz?["scopes"] as? [String], "\(op.id) scopes is not a list")
      #expect(
        Set(scopes) == Set(permission.scopes.map(\.rawValue)), "\(op.id) scopes differ from the catalog")
      let floor =
        switch permission.floor {
        case .byTier: "by-tier"
        case .condition(let condition): condition.rawValue
        }
      #expect(op.authz?["condition"] as? String == floor, "\(op.id) condition differs from the catalog")
    }
  }

  @Test(.timeLimit(.minutes(1))) func onlyAllowlistedOperationsArePublic() {
    for op in operations where op.authz?["permission"] as? String == "public" {
      #expect(Self.publicOperations.contains(op.id), "\(op.id) is public but not allowlisted")
    }
  }

  /// Publishing rosters, checkpoints and clock resets and the enrollment authority's operations, and nothing else,
  /// rest on the object's signature rule alone.
  @Test(.timeLimit(.minutes(1))) func onlyRosterAndAuthorityOperationsRestOnTheRosterSigners() {
    let named = Set(operations.filter { $0.authz?["permission"] as? String == "roster-signers" }.map(\.id))
    #expect(named == Self.rosterSignerOperations)
    for op in operations where Self.rosterSignerOperations.contains(op.id) {
      #expect(op.authz?["scopes"] as? [String] == [], "\(op.id) names scopes")
      #expect(op.authz?["condition"] as? String == "none", "\(op.id) names a condition")
      #expect(
        op.method == (Self.rosterSignerReads.contains(op.id) ? "post" : "put"),
        "\(op.id) has the wrong method")
      // Workers verify rosters themselves, on the heartbeat-reply path, not through these operations.
      #expect(op.authz?["verifiers"] as? [String] == ["coordinator"], "\(op.id) lists other verifiers")
    }
  }

  /// Publishing a node's own prekey, and nothing else, rests on the node's own signature; the coordinator checks
  /// it, and every submitter checks it again before sealing to it.
  @Test(.timeLimit(.minutes(1))) func onlyPrekeyPublicationRestsOnTheNodesOwnSignature() {
    let named = Set(operations.filter { $0.authz?["permission"] as? String == "prekey-signers" }.map(\.id))
    #expect(named == Self.prekeySignerOperations)
    for op in operations where Self.prekeySignerOperations.contains(op.id) {
      #expect(op.authz?["scopes"] as? [String] == [], "\(op.id) names scopes")
      #expect(op.authz?["condition"] as? String == "none", "\(op.id) names a condition")
      #expect(op.method == "put", "\(op.id) is not a PUT")
      #expect(op.authz?["verifiers"] as? [String] == ["coordinator"], "\(op.id) lists other verifiers")
    }
  }

  /// Every enrollment operation and the relay admission record, and nothing else, are `direct`: the coordinator
  /// answers each only on a direct connection, never through a relay.
  @Test(.timeLimit(.minutes(1))) func enrollmentIsNeverRelayed() {
    let direct = Set(operations.filter { $0.authz?["transport"] as? String == "direct" }.map(\.id))
    #expect(direct == Self.enrollmentOperations.union(Self.relayAdmissionOperations))
    let underEnrollment = Set(operations.filter { $0.path.hasPrefix("/enrollment/") }.map(\.id))
    #expect(underEnrollment == Self.enrollmentOperations)
  }

  @Test(.timeLimit(.minutes(1))) func conditionsAndTransportsAreValid() {
    for op in operations {
      let condition = op.authz?["condition"] as? String ?? ""
      let transport = op.authz?["transport"] as? String ?? ""
      #expect(Self.conditions.contains(condition), "\(op.id) has unknown condition \(condition)")
      #expect(Self.transports.contains(transport), "\(op.id) has unknown transport \(transport)")
      if condition == "console" {
        #expect(transport == "vault-local", "\(op.id) is console-only but not vault-local")
      }
    }
  }

  @Test(.timeLimit(.minutes(1))) func scopesNameRosterGrantDimensions() throws {
    let dimensions = try Self.grantScopeDimensions()
    for op in operations {
      let scopes = try #require(op.authz?["scopes"] as? [String], "\(op.id) scopes is not a list")
      #expect(Set(scopes).isSubset(of: dimensions), "\(op.id) names unknown scopes \(scopes)")
    }
  }

  @Test(.timeLimit(.minutes(1))) func verifiersAreKnownParties() throws {
    for op in operations {
      let verifiers = try #require(op.authz?["verifiers"] as? [String], "\(op.id) verifiers is not a list")
      #expect(!verifiers.isEmpty, "\(op.id) names no verifier")
      #expect(Set(verifiers).isSubset(of: Self.verifiers), "\(op.id) names unknown verifiers \(verifiers)")
    }
  }

  /// Why an annotation's `enforced` and `tracking` are not allowed, or nil when they are.
  static func enforcementProblem(_ authz: [String: Any]?) -> String? {
    let enforced = authz?["enforced"] as? String ?? ""
    let tracking = authz?["tracking"] as? String
    if enforced == "full" {
      return tracking == nil ? nil : "is fully enforced but names a tracking issue"
    }
    guard partialEnforcementLevels.contains(enforced) else {
      return "has enforcement \(enforced), short of full"
    }
    guard tracking?.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+#[0-9]+/) != nil else {
      return "is not fully enforced and names no tracking issue as owner/repo#number"
    }
    return nil
  }

  @Test(.timeLimit(.minutes(1))) func everyOperationIsFullyEnforced() {
    for op in operations {
      let problem = Self.enforcementProblem(op.authz)
      #expect(problem == nil, "\(op.id) \(problem ?? "")")
    }
  }

  /// The levels short of `full` the spec still defines are refused, with or without a tracking issue.
  @Test(.timeLimit(.minutes(1))) func anOperationShortOfFullEnforcementIsRefused() {
    for level in ["coordinator-grants", "kind-gates-only", ""] {
      #expect(Self.enforcementProblem(["enforced": level, "tracking": "diamondgate/cerebryte#12"]) != nil)
      #expect(Self.enforcementProblem(["enforced": level]) != nil)
    }
    #expect(Self.enforcementProblem(["enforced": "full"]) == nil)
    #expect(Self.enforcementProblem(["enforced": "full", "tracking": "diamondgate/cerebryte#12"]) != nil)
  }

  /// Workers check the job specs and cancels they act on themselves (docs/spec/worker.md).
  @Test(.timeLimit(.minutes(1))) func workersVerifyJobSpecsAndCancels() throws {
    for id in ["submitJob", "cancelJob"] {
      let op = try #require(operations.first { $0.id == id })
      #expect(
        (op.authz?["verifiers"] as? [String])?.contains("worker") == true, "\(id) is not verified by workers")
    }
  }

  /// The coordinator verifies every operation but job submission, whose specs the workers and the vault verify.
  /// The coordinator's grant enforcement tests take the others, so none may drop out of them unnoticed.
  @Test(.timeLimit(.minutes(1))) func onlyJobSubmissionIsLeftToTheWorkers() {
    let unverified = operations.filter { op in
      (op.authz?["verifiers"] as? [String])?.contains("coordinator") != true
    }
    #expect(unverified.map(\.id) == ["submitJob"])
  }

  @Test(.timeLimit(.minutes(1))) func stateChangingOperationsCarryOneSignedObject() {
    for op in operations where Self.stateChangingMethods.contains(op.method) {
      let mediaType = Self.unsignedStateChangingOperations[op.id]?.mediaType ?? Self.signedObjectMediaType
      #expect(op.requestMediaTypes == [mediaType], "\(op.id) must take exactly one \(mediaType) body")
    }
    // The allowlist names exactly operations that exist, each under its permission, so none is left behind
    // unnoticed.
    for (id, allowed) in Self.unsignedStateChangingOperations {
      let op = operations.first { $0.id == id }
      #expect(
        op?.authz?["permission"] as? String == allowed.permission,
        "\(id) is allowlisted but not \(allowed.permission)")
    }
    for op in operations where !Self.stateChangingMethods.contains(op.method) {
      #expect(op.requestMediaTypes == nil, "\(op.id) is a read and must not take a body")
    }
  }

  // MARK: Sessions

  @Test(.timeLimit(.minutes(1))) func everyOperationSaysHowItTravelsInASession() {
    for op in operations {
      let use = op.authz?["session"] as? String ?? ""
      #expect(Self.sessionUses.contains(use), "\(op.id) has unknown session use \(use)")
    }
  }

  /// A read is not signed, so only the session says who asks: every read but the public ones must travel in one. So
  /// must every signed request but the five answered outside a session, the long-poll among them.
  @Test(.timeLimit(.minutes(1))) func readsAndSignedRequestsMustTravelInASession() {
    let required = Set(operations.filter { $0.authz?["session"] as? String == "required" }.map(\.id))
    let reads = Set(
      operations.filter { op in
        !Self.stateChangingMethods.contains(op.method) && op.authz?["permission"] as? String != "public"
      }.map(\.id))
    #expect(
      reads == [
        "getJob", "listJobs", "getSchedulingTuning", "getMetrics", "getMetricsText", "getNodeMetricsReport",
      ])
    let signed = Set(
      operations.filter { $0.requestMediaTypes == [Self.signedObjectMediaType] }.map(\.id)
    )
    .subtracting(Self.sessionOperations).subtracting(Self.enrollmentOperations)
    .subtracting(Self.answeredOutsideSessions)
    #expect(
      signed == [
        "submitJob", "cancelJob", "claimJob", "startAttempt", "reportAttemptResult", "reportHeartbeat",
        "reportNodeMetrics", "setSchedulingTuning", "publishPrekey",
      ])
    #expect(required == reads.union(signed))
    #expect(Self.longPollOperations.isSubset(of: required))
  }

  /// The metrics reads, JSON, text and a node's signed report, rest on `metrics.read` alone: no scope, no condition,
  /// since a read carries no evidence; they are relayable and travel only in a session.
  @Test(.timeLimit(.minutes(1))) func theMetricsReadsRestOnMetricsRead() throws {
    let reads = operations.filter { $0.authz?["permission"] as? String == "metrics.read" }
    #expect(Set(reads.map(\.id)) == ["getMetrics", "getMetricsText", "getNodeMetricsReport"])
    for op in reads {
      #expect(op.method == "get", "\(op.id) is not a GET")
      #expect(
        op.path.hasPrefix("/metrics") || op.path == "/nodes/{nodeId}/metrics-report",
        "\(op.id) is not a metrics path")
      #expect(op.authz?["scopes"] as? [String] == [], "\(op.id) names scopes")
      #expect(op.authz?["condition"] as? String == "none", "\(op.id) names a condition")
      #expect(op.authz?["verifiers"] as? [String] == ["coordinator"], "\(op.id) lists other verifiers")
      #expect(op.authz?["transport"] as? String == "any", "\(op.id) is not offered on every transport")
      #expect(op.authz?["session"] as? String == "required", "\(op.id) may travel outside a session")
    }
    let cataloged = try #require(Permission.catalog.first { $0.name == "metrics.read" })
    #expect(cataloged.scopes.isEmpty)
    #expect(cataloged.floor == .condition(.none))
    #expect(cataloged.boundTo == .anyone)
  }

  /// The handshake and the frames come before a session or are one, enrollment is never relayed, and the health
  /// check needs none: none travels in a session.
  @Test(.timeLimit(.minutes(1))) func theHandshakeEnrollmentAndHealthNeverTravelInASession() {
    let never = Set(operations.filter { $0.authz?["session"] as? String == "never" }.map(\.id))
    #expect(never == Self.sessionOperations.union(Self.enrollmentOperations).union(["getHealth"]))
  }

  /// Only the five signed operations answered outside a session may travel either way: each is signed by itself.
  @Test(.timeLimit(.minutes(1))) func onlyTheFiveExceptionsMayTravelEitherWay() {
    for op in operations where op.authz?["session"] as? String == "optional" {
      #expect(op.requestMediaTypes == [Self.signedObjectMediaType], "\(op.id) is optional but not signed")
    }
    let optional = Set(operations.filter { $0.authz?["session"] as? String == "optional" }.map(\.id))
    #expect(optional == Self.answeredOutsideSessions)
  }

  /// The handshake rests on the hello's own signer, any active identity, and the frames on the session's peer; no
  /// other operation names either value, and neither is a grant.
  @Test(.timeLimit(.minutes(1))) func onlyTheHandshakeAndTheFramesRestOnTheSession() {
    func named(_ permission: String) -> Set<String> {
      Set(operations.filter { $0.authz?["permission"] as? String == permission }.map(\.id))
    }
    #expect(named("handshake-signers") == ["openSession"])
    #expect(named("session-peer") == ["exchangeSessionFrame"])
    for op in operations where Self.sessionOperations.contains(op.id) {
      #expect(op.path.hasPrefix("/sessions"), "\(op.id) is not under /sessions")
      #expect(op.authz?["scopes"] as? [String] == [], "\(op.id) names scopes")
      #expect(op.authz?["condition"] as? String == "none", "\(op.id) names a condition")
      #expect(op.authz?["verifiers"] as? [String] == ["coordinator"], "\(op.id) lists other verifiers")
      // The relay will carry the handshake and the frames as they are.
      #expect(op.authz?["transport"] as? String == "any", "\(op.id) is not offered on every transport")
    }
    let underSessions = Set(operations.filter { $0.path.hasPrefix("/sessions") }.map(\.id))
    #expect(underSessions == Self.sessionOperations)
  }

  /// The hello is one signed object; the accept comes back as one.
  @Test(.timeLimit(.minutes(1))) func theHandshakeTakesTheHelloAsASignedObject() throws {
    let open = try #require(operations.first { $0.id == "openSession" })
    #expect(open.method == "post")
    #expect(open.requestMediaTypes == [Self.signedObjectMediaType])
    let exchange = try #require(operations.first { $0.id == "exchangeSessionFrame" })
    #expect(exchange.method == "post")
  }
}

import Testing

/// Guards the node-local API (`Sources/CerebryteLocalAPI/openapi.yaml`): the scrape listener's one read, served on a
/// listener of its own beside the control API, never on it, never in a session and never relayed
/// (docs/permissions.md, "Node-local operations").
@Suite(.timeLimit(.minutes(1)))
struct LocalAPIGuardTests {
  static let transport = "node-local"
  static let permission = "local-scrape"

  let local: AuthzGuardTests.Document
  let control: AuthzGuardTests.Document

  init() throws {
    local = try AuthzGuardTests.load("Sources/CerebryteLocalAPI/openapi.yaml")
    control = try AuthzGuardTests.load("Sources/CerebryteAPI/openapi.yaml")
  }

  @Test(.timeLimit(.minutes(1))) func everyOperationDeclaresAuthz() throws {
    #expect(!local.operations.isEmpty)
    for op in local.operations {
      let authz = try #require(op.authz, "\(op.id) has no x-cerebryte-authz")
      #expect(
        Set(authz.keys).isSuperset(of: AuthzGuardTests.requiredKeys), "\(op.id) is missing authz keys")
      #expect(authz["enforced"] as? String == "full", "\(op.id) is not fully enforced")
      #expect(authz["tracking"] == nil, "\(op.id) names a tracking issue")
    }
  }

  /// The scrape token is the document's one permission; it is not a roster grant, and the control API never names it.
  @Test(.timeLimit(.minutes(1))) func theRegistryIsTheScrapeTokenAlone() {
    #expect(local.registry == [Self.permission])
    #expect(!control.registry.contains(Self.permission))
  }

  /// One operation: the metrics as text, at `/metrics`, read with GET and no body.
  @Test(.timeLimit(.minutes(1))) func theOnlyOperationIsTheMetricsScrape() throws {
    #expect(local.operations.map(\.id) == ["getLocalMetrics"])
    let scrape = try #require(local.operations.first)
    #expect(scrape.path == "/metrics")
    #expect(scrape.method == "get")
    #expect(scrape.requestMediaTypes == nil)
  }

  @Test(.timeLimit(.minutes(1))) func itIsNodeLocalAndNeverTravelsInASession() {
    for op in local.operations {
      #expect(op.authz?["permission"] as? String == Self.permission, "\(op.id) names another permission")
      #expect(op.authz?["transport"] as? String == Self.transport, "\(op.id) is not node-local")
      #expect(op.authz?["session"] as? String == "never", "\(op.id) may travel in a session")
      #expect(op.authz?["scopes"] as? [String] == [], "\(op.id) names scopes")
      #expect(op.authz?["condition"] as? String == "none", "\(op.id) names a condition")
      let verifiers = op.authz?["verifiers"] as? [String] ?? []
      #expect(!verifiers.isEmpty, "\(op.id) names no verifier")
      #expect(
        Set(verifiers).isSubset(of: ["coordinator", "worker", "gateway"]), "\(op.id) names another verifier")
    }
  }

  /// The control API's operations are never node-local, and none rests on the scrape token.
  @Test(.timeLimit(.minutes(1))) func theControlAPINamesNeitherTheLocalTransportNorItsPermission() {
    for op in control.operations {
      #expect(op.authz?["transport"] as? String != Self.transport, "\(op.id) is node-local")
      #expect(op.authz?["permission"] as? String != Self.permission, "\(op.id) rests on the scrape token")
    }
  }

  /// The scrape answers the text format, or 401 for a missing or wrong token, and says nothing else without one.
  /// With the token, a refusal it declares is a `Problem`.
  @Test(.timeLimit(.minutes(1))) func theScrapeAnswersTextOrRefusesTheToken() throws {
    let responses = try #require(local.responses["getLocalMetrics"])
    #expect(Set(responses.keys) == ["200", "400", "401", "406", "500"])
    let ok = try #require(responses["200"] as? [String: Any])
    let content = try #require(ok["content"] as? [String: Any])
    #expect(Set(content.keys) == ["text/plain; version=0.0.4"])
    for status in ["400", "401", "406", "500"] {
      let refusal = try #require(responses[status] as? [String: Any], "\(status)")
      let body = try #require(refusal["content"] as? [String: Any], "\(status)")
      let json = try #require(body["application/json"] as? [String: Any], "\(status)")
      let schema = try #require(json["schema"] as? [String: Any], "\(status)")
      #expect(schema["$ref"] as? String == "#/components/schemas/Problem", "\(status)")
    }
  }
}

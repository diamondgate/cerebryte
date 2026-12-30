import CerebryteProtocol
import Foundation
import Testing
import Yams

/// Guards the model gateway's API (`Sources/CerebryteGatewayAPI/openapi.yaml`): operations a gateway answers, each only
/// inside a routed session with it, never asked of the coordinator (docs/spec/gateway.md, "Operations").
@Suite(.timeLimit(.minutes(1)))
struct GatewayAPIGuardTests {
  static let path = "Sources/CerebryteGatewayAPI/openapi.yaml"
  static let verifier = "gateway"

  let gateway: AuthzGuardTests.Document
  let control: AuthzGuardTests.Document

  init() throws {
    gateway = try AuthzGuardTests.load(Self.path)
    control = try AuthzGuardTests.load("Sources/CerebryteAPI/openapi.yaml")
  }

  @Test(.timeLimit(.minutes(1))) func everyOperationDeclaresAuthz() throws {
    #expect(!gateway.operations.isEmpty)
    for op in gateway.operations {
      let authz = try #require(op.authz, "\(op.id) has no x-cerebryte-authz")
      #expect(
        Set(authz.keys).isSuperset(of: AuthzGuardTests.requiredKeys), "\(op.id) is missing authz keys")
      #expect(authz["enforced"] as? String == "full", "\(op.id) is not fully enforced")
      #expect(authz["tracking"] == nil, "\(op.id) names a tracking issue")
    }
  }

  /// The model permissions a device holds, both in the catalog; never one a node serves or routes by.
  @Test(.timeLimit(.minutes(1))) func theRegistryIsTheModelPermissionsOfTheCatalog() {
    #expect(gateway.registry == ["model.invoke", "model.usage.read"])
    #expect(gateway.registry.isSubset(of: Set(Permission.catalog.map(\.name))))
  }

  /// The start body's media type (docs/spec/gateway.md, "The start body").
  static let modelStartMediaType = "application/vnd.cerebryte.model-start"
  /// The one class of state-changing operation whose body is signed, not a signed object of the control API's: the
  /// start body, a `model-request` object with the provider request it binds, inside the peer's session
  /// (#50 item 7). A second is a decision, never an edit of the API alone.
  static let signedBodyInASession: Set<String> = ["startModelRequest"]
  /// The operations on a request the peer started, with no body: what they do rests on the start's own signature,
  /// the peer the session proved and the peer's grant for the request's route as the roster now has it.
  static let onAStartedRequest: Set<String> = ["readModelStream", "cancelModelRequest"]

  @Test(.timeLimit(.minutes(1))) func itsOperationsAreTheListingTheRequestsAndTheUsageNoneTheControlAPIs() {
    #expect(
      Set(gateway.operations.map(\.id)) == [
        "listModelRoutes", "startModelRequest", "readModelStream", "cancelModelRequest", "getModelUsage",
      ])
    #expect(gateway.operations.count == 5)
    #expect(Set(gateway.operations.map(\.id)).isDisjoint(with: Set(control.operations.map(\.id))))
  }

  /// A start's body is the start body alone, and it is the only operation with a body: the class "signed body,
  /// session required". Reads and cancels take none, and travel only in a session too.
  @Test(.timeLimit(.minutes(1))) func onlyTheStartTakesABodyAndItIsTheSignedStartBody() throws {
    for op in gateway.operations {
      if Self.signedBodyInASession.contains(op.id) {
        #expect(op.method == "post", "\(op.id) is not a POST")
        #expect(op.requestMediaTypes == [Self.modelStartMediaType], "\(op.id) takes another body")
        #expect(op.authz?["session"] as? String == "required", "\(op.id) may travel outside a session")
      } else {
        #expect(op.requestMediaTypes == nil, "\(op.id) takes a body")
      }
    }
    let start = try #require(gateway.operations.first { $0.id == "startModelRequest" })
    #expect(start.path == "/model/requests")
    #expect(!control.operations.contains { $0.requestMediaTypes?.contains(Self.modelStartMediaType) == true })
  }

  /// The start and the operations on a started request rest on `model.invoke` for the request's route, the catalog's
  /// scope and condition: the grant is checked at each, so a grant that ends stops what it allowed.
  @Test(.timeLimit(.minutes(1))) func theModelRequestOperationsRestOnModelInvokeForTheRoute() throws {
    #expect(
      Set(gateway.operations.map(\.id))
        == Set(["listModelRoutes", "getModelUsage"]).union(Self.signedBodyInASession).union(
          Self.onAStartedRequest))
    for id in Self.signedBodyInASession.union(Self.onAStartedRequest) {
      let op = try #require(gateway.operations.first { $0.id == id })
      #expect(op.path.hasPrefix("/model/requests"), "\(id)")
      #expect(op.authz?["permission"] as? String == "model.invoke", "\(id)")
      #expect(op.authz?["scopes"] as? [String] == ["model_routes"], "\(id)")
      #expect(op.authz?["condition"] as? String == "none", "\(id)")
      #expect(op.authz?["also_requires"] == nil, "\(id)")
    }
    let read = try #require(gateway.operations.first { $0.id == "readModelStream" })
    #expect(read.method == "get")
    #expect(read.path == "/model/requests/{request_id}/stream")
    let cancel = try #require(gateway.operations.first { $0.id == "cancelModelRequest" })
    #expect(cancel.method == "post")
    #expect(cancel.path == "/model/requests/{request_id}/cancel")
  }

  /// The gateway has no listener of its own: every operation reaches it in a session, whatever carried the session.
  @Test(.timeLimit(.minutes(1))) func everyOperationIsTheGatewaysAndTravelsOnlyInASession() {
    for op in gateway.operations {
      #expect(op.authz?["verifiers"] as? [String] == [Self.verifier], "\(op.id) lists other verifiers")
      #expect(op.authz?["session"] as? String == "required", "\(op.id) may travel outside a session")
      #expect(op.authz?["transport"] as? String == "any", "\(op.id) is not offered on every transport")
    }
  }

  /// The listing is a read on `model.invoke`, its scopes and condition those of the catalog's entry.
  @Test(.timeLimit(.minutes(1))) func theListingIsAReadOnModelInvoke() throws {
    let listing = try #require(gateway.operations.first { $0.id == "listModelRoutes" })
    #expect(listing.method == "get")
    #expect(listing.path == "/model/routes")
    #expect(listing.requestMediaTypes == nil)
    #expect(listing.authz?["permission"] as? String == "model.invoke")
    #expect(listing.authz?["scopes"] as? [String] == ["model_routes"])
    #expect(listing.authz?["condition"] as? String == "none")
    let cataloged = try #require(Permission.catalog.first { $0.name == "model.invoke" })
    #expect(Set(cataloged.scopes.map(\.rawValue)) == ["model_routes"])
    #expect(cataloged.floor == .condition(.none))
  }

  /// The usage read rests on `model.usage.read`, its scope and condition the catalog's entry's: `own`, so a grant
  /// scoped to it reads its own identity's requests alone. It is a read with no body, answering its totals or a
  /// `Problem`.
  @Test(.timeLimit(.minutes(1))) func theUsageReadRestsOnModelUsageReadScopedByOwn() throws {
    let usage = try #require(gateway.operations.first { $0.id == "getModelUsage" })
    #expect(usage.method == "get")
    #expect(usage.path == "/model/usage")
    #expect(usage.requestMediaTypes == nil)
    #expect(usage.authz?["permission"] as? String == "model.usage.read")
    #expect(usage.authz?["scopes"] as? [String] == ["own"])
    #expect(usage.authz?["condition"] as? String == "none")
    #expect(usage.authz?["also_requires"] == nil)
    let cataloged = try #require(Permission.catalog.first { $0.name == "model.usage.read" })
    #expect(Set(cataloged.scopes.map(\.rawValue)) == ["own"])
    #expect(cataloged.floor == .condition(.none))
    let responses = try #require(gateway.responses["getModelUsage"])
    #expect(Set(responses.keys) == ["200", "default"])
    let refusal = try #require(responses["default"] as? [String: Any])
    #expect(refusal["$ref"] as? String == "#/components/responses/Problem")
  }

  /// Serving and routing are what a node holds, never what a request rests on.
  @Test(.timeLimit(.minutes(1))) func noOperationRestsOnServingOrRouting() {
    for op in gateway.operations {
      let named =
        [op.authz?["permission"] as? String].compactMap { $0 }
        + (op.authz?["also_requires"] as? [String] ?? [])
      #expect(Set(named).isDisjoint(with: ["node.model.serve", "node.route"]), "\(op.id) names \(named)")
    }
  }

  /// The listing answers its routes, or a `Problem`: 403 for a grant not held, 503 for a stale roster or a clock that
  /// refuses work, and any other refusal.
  @Test(.timeLimit(.minutes(1))) func theListingAnswersItsRoutesOrAProblem() throws {
    let responses = try #require(gateway.responses["listModelRoutes"])
    #expect(Set(responses.keys) == ["200", "403", "503", "default"])
    for status in ["403", "503", "default"] {
      let refusal = try #require(responses[status] as? [String: Any], "\(status)")
      #expect(refusal["$ref"] as? String == "#/components/responses/Problem", "\(status)")
    }
  }

  /// Each model request operation answers its one success, or a `Problem`.
  @Test(.timeLimit(.minutes(1))) func eachModelRequestOperationAnswersItsSuccessOrAProblem() throws {
    for (id, success) in [
      ("startModelRequest", "202"), ("readModelStream", "200"), ("cancelModelRequest", "204"),
    ] {
      let responses = try #require(gateway.responses[id])
      #expect(Set(responses.keys) == [success, "default"], "\(id)")
      let refusal = try #require(responses["default"] as? [String: Any], "\(id)")
      #expect(refusal["$ref"] as? String == "#/components/responses/Problem", "\(id)")
    }
  }

  /// No schema closes itself to members it does not name, so the gateway can add to an answer and a client still
  /// reads it.
  @Test(.timeLimit(.minutes(1))) func everySchemaIsOpenToAdditions() throws {
    let specURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(Self.path)
    let spec = try #require(
      try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
    let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: [String: Any]])
    #expect(
      Set(schemas.keys) == [
        "ModelRoutes", "ModelRoute", "ModelPrices", "ModelRequestStarted", "ModelStream", "UpstreamHead",
        "ModelRequestEnd", "ModelUsage", "UsageDay", "UsageMonth", "UsageBudget", "Problem",
      ])
    for (name, schema) in schemas {
      #expect(schema["additionalProperties"] as? Bool != false, "\(name) refuses members it does not name")
    }
  }

  /// A route is listed with every member a client needs to build a request it takes, each always there but
  /// `fallback_prices`, which comes only with `fallbacks`; its efforts always, an array of strings, empty for none.
  @Test(.timeLimit(.minutes(1))) func aRouteIsListedWithWhatARequestNeeds() throws {
    let specURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(Self.path)
    let spec = try #require(
      try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
    let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: [String: Any]])
    let route = try #require(schemas["ModelRoute"])
    let required = try #require(route["required"] as? [String])
    let members = [
      "name", "dialect", "model", "max_tokens", "prices", "versions", "betas", "efforts", "fallbacks",
    ]
    #expect(Set(required) == Set(members))
    let properties = try #require(route["properties"] as? [String: [String: Any]])
    #expect(Set(properties.keys) == Set(members + ["fallback_prices"]))
    let efforts = try #require(properties["efforts"])
    #expect(efforts["type"] as? String == "array")
    #expect(efforts["minItems"] == nil)
    #expect((efforts["items"] as? [String: Any])?["type"] as? String == "string")
  }

  /// The coordinator answers none of the gateway's operations, and no operation of its API names the gateway.
  @Test(.timeLimit(.minutes(1))) func theControlAPINamesNoGatewayOperation() {
    for op in control.operations {
      let verifiers = op.authz?["verifiers"] as? [String] ?? []
      #expect(!verifiers.contains(Self.verifier), "\(op.id) names the gateway")
      #expect(!op.path.hasPrefix("/model"), "\(op.id) is under /model")
    }
  }
}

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

  @Test(.timeLimit(.minutes(1))) func itsOperationsAreTheListingAloneAndNoneIsTheControlAPIs() {
    #expect(gateway.operations.map(\.id) == ["listModelRoutes"])
    #expect(Set(gateway.operations.map(\.id)).isDisjoint(with: Set(control.operations.map(\.id))))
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

  /// No schema closes itself to members it does not name, so the gateway can add to an answer and a client still
  /// reads it.
  @Test(.timeLimit(.minutes(1))) func everySchemaIsOpenToAdditions() throws {
    let specURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(Self.path)
    let spec = try #require(
      try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
    let schemas = try #require((spec["components"] as? [String: Any])?["schemas"] as? [String: [String: Any]])
    #expect(Set(schemas.keys) == ["ModelRoutes", "ModelRoute", "ModelPrices", "Problem"])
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

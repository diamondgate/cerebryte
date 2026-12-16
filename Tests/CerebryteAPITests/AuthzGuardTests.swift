import Foundation
import Testing
import Yams

/// Guards the rule that every operation declares its required permission
/// (docs/permissions.md, `x-cerebryte-authz`).
struct AuthzGuardTests {
  static let httpMethods: Set<String> = ["get", "put", "post", "delete", "patch", "head", "options", "trace"]
  static let requiredKeys: Set<String> = [
    "permission", "scopes", "condition", "verifiers", "transport", "audit",
  ]
  static let conditions: Set<String> = ["none", "device", "vault", "console", "by-tier"]
  static let transports: Set<String> = ["any", "vault-local"]
  /// Operations allowed to be unauthenticated. Keep this list short and reviewed.
  static let publicOperations: Set<String> = ["getHealth"]

  struct Operation {
    let id: String
    let authz: [String: Any]?
  }

  let registry: Set<String>
  let operations: [Operation]

  init() throws {
    let specURL = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("Sources/CerebryteAPI/openapi.yaml")
    let spec = try #require(
      try Yams.load(yaml: String(contentsOf: specURL, encoding: .utf8)) as? [String: Any])
    registry = Set(try #require(spec["x-cerebryte-permissions"] as? [String]))
    let paths = try #require(spec["paths"] as? [String: [String: Any]])
    operations = paths.values.flatMap { item in
      item.compactMap { method, value -> Operation? in
        guard Self.httpMethods.contains(method), let op = value as? [String: Any] else { return nil }
        return Operation(
          id: op["operationId"] as? String ?? "?", authz: op["x-cerebryte-authz"] as? [String: Any])
      }
    }
  }

  @Test func specHasOperations() {
    #expect(!operations.isEmpty)
  }

  @Test func everyOperationDeclaresAuthz() throws {
    for op in operations {
      let authz = try #require(op.authz, "\(op.id) has no x-cerebryte-authz")
      #expect(Set(authz.keys).isSuperset(of: Self.requiredKeys), "\(op.id) is missing authz keys")
    }
  }

  @Test func permissionsAreRegistered() {
    for op in operations {
      let permission = op.authz?["permission"] as? String ?? ""
      #expect(registry.contains(permission), "\(op.id) names unregistered permission \(permission)")
    }
  }

  @Test func onlyAllowlistedOperationsArePublic() {
    for op in operations where op.authz?["permission"] as? String == "public" {
      #expect(Self.publicOperations.contains(op.id), "\(op.id) is public but not allowlisted")
    }
  }

  @Test func conditionsAndTransportsAreValid() {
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
}

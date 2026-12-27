import Foundation
import Testing

@testable import CerebryteProtocol

// Grant evaluation vectors (spec/vectors/grants.json, docs/spec/grants.md): every verifier that evaluates grants
// must give these decisions. The file holds no keys, so it is generated deterministically. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func grantVectorsEvaluateAsSpecified() throws {
  #expect(try GrantVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1))) func grantVectorsAreTheGeneratorsOutput() throws {
  #expect(try GrantVectorFile.encoded(GrantVectorFile.generated()) == Data(contentsOf: GrantVectorFile.url))
}

@Test(.timeLimit(.minutes(1))) func grantVectorsCoverEveryDecision() throws {
  let expected = Set(try GrantVectorFile.load().cases.map(\.expect))
  for reason in ["allowed"] + AuthorizationDenial.allCases.map(\.rawValue) {
    #expect(expected.contains(reason), "no vector for \(reason)")
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeGrantVectors() throws {
  try GrantVectorFile.encoded(GrantVectorFile.generated()).write(to: GrantVectorFile.url)
}

// MARK: - File format

struct GrantVectorFile: Codable {
  static let url = vectorURL("grants.json")

  var description: String
  /// Hex. The file holds no signed roster, so this stands for the content hash of the one it describes.
  var rosterContentHash: String
  var tiers: [RosterTier]
  var roles: [RosterRole]
  var identities: [GrantVectorIdentity]
  var cases: [GrantVectorCase]

  enum CodingKeys: String, CodingKey {
    case description
    case rosterContentHash = "roster_content_hash"
    case tiers, roles, identities, cases
  }

  static func load() throws -> GrantVectorFile {
    try JSONDecoder().decode(GrantVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: GrantVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() throws -> [String] {
    let evaluator = GrantEvaluator(
      document: RosterDocument(
        fleetID: Fixture.fleet, version: 1, previousHash: nil, epoch: 1, minimumEngineVersion: "0.1.0",
        minimumSuite: 1, tiers: tiers, roles: roles, identities: identities.map(\.rosterIdentity),
        vaultNodes: [],
        releaseKeys: [], recoveryKey: nil),
      contentHash: try Self.bytes(rosterContentHash))
    var found: [String] = []
    for vectorCase in cases {
      guard let permission = Permission.named(vectorCase.permission) else {
        throw VectorError(description: "\(vectorCase.name): unknown permission \(vectorCase.permission)")
      }
      let evidence = AuthorizationEvidence(
        presence: vectorCase.presence,
        rosterContentHash: try Self.bytes(vectorCase.evidenceRosterContentHash ?? rosterContentHash))
      let decision =
        if let attributes = vectorCase.attributes {
          evaluator.evaluate(
            permission, by: vectorCase.subject,
            attributes: RequestAttributes(
              jobClass: attributes.jobClass, nodeLabels: attributes.nodeLabels.map(Set.init),
              own: attributes.own, tiers: attributes.tiers.map(Set.init),
              repos: attributes.repos.map(Set.init), route: attributes.route),
            evidence: evidence, at: vectorCase.at)
        } else {
          evaluator.holds(permission, by: vectorCase.subject, evidence: evidence, at: vectorCase.at)
        }
      let result =
        switch decision {
        case .allowed: "allowed"
        case .denied(let denial): denial.rawValue
        }
      if result != vectorCase.expect {
        found.append("\(vectorCase.name): expected \(vectorCase.expect), got \(result)")
      }
    }
    return found
  }
}

/// An identity as evaluation sees it: no keys, only the presence key's protection record.
extension GrantVectorFile {
  static func bytes(_ hex: String) throws -> Data {
    let digits = Array(hex.utf8)
    guard digits.count.isMultiple(of: 2) else { throw VectorError(description: "odd-length hex \(hex)") }
    return Data(
      try stride(from: 0, to: digits.count, by: 2).map { index in
        guard let byte = UInt8(String(decoding: digits[index...index + 1], as: UTF8.self), radix: 16) else {
          throw VectorError(description: "invalid hex \(hex)")
        }
        return byte
      })
  }
}

struct GrantVectorIdentity: Codable {
  var id: String
  var kind: IdentityKind
  var presenceKeyProtection: KeyProtection?
  var bindings: [RoleBinding]
  var status: IdentityStatus
  var expires: Int64?

  var rosterIdentity: RosterIdentity {
    let placeholder = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    return RosterIdentity(
      id: id, kind: kind, owner: "operator",
      identityKey: RosterPublicKey(publicKey: Data(id.utf8), protection: placeholder),
      presenceKey: presenceKeyProtection.map {
        RosterPublicKey(publicKey: Data(("presence-" + id).utf8), protection: $0)
      },
      deviceClass: "mac", labels: [], bindings: bindings, status: status, expires: expires)
  }

  enum CodingKeys: String, CodingKey {
    case id, kind
    case presenceKeyProtection = "presence_key_protection"
    case bindings, status, expires
  }
}

/// One decision. Without `attributes` the case asks whether the subject holds the permission at all.
struct GrantVectorCase: Codable {
  var name: String
  var description: String
  var permission: String
  var subject: String
  var attributes: GrantVectorAttributes?
  /// Whether the request carries a presence signature by its own signer.
  var presence: Bool
  /// Hex: the content hash of the roster the request's signatures were checked against, when not the vectors'
  /// roster.
  var evidenceRosterContentHash: String?
  var at: Int64
  var expect: String

  enum CodingKeys: String, CodingKey {
    case name, description, permission, subject, attributes, presence
    case evidenceRosterContentHash = "evidence_roster_content_hash"
    case at, expect
  }
}

struct GrantVectorAttributes: Codable {
  var jobClass: String?
  var nodeLabels: [String]?
  var own: Bool?
  var tiers: [String]?
  var repos: [String]?
  var route: String?

  enum CodingKeys: String, CodingKey {
    case jobClass = "job_class"
    case nodeLabels = "node_labels"
    case own, tiers, repos, route
  }
}

// MARK: - Generator

extension GrantVectorFile {
  private static let now: Int64 = 1_800_000_000

  static func generated() -> GrantVectorFile {
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func grant(_ permission: String, _ scope: GrantScope = GrantScope(), _ condition: GrantCondition = .none)
      -> Grant
    {
      Grant(permission: permission, scope: scope, condition: condition)
    }
    func subject(
      _ id: String, _ kind: IdentityKind = .operatorDevice, presence: KeyProtection? = hardware,
      roles: [String] = [], bindings: [RoleBinding] = [], status: IdentityStatus = .active,
      expires: Int64? = nil
    ) -> GrantVectorIdentity {
      GrantVectorIdentity(
        id: id, kind: kind, presenceKeyProtection: presence,
        bindings: bindings + roles.map { RoleBinding(role: $0, scope: nil, expires: nil) }, status: status,
        expires: expires)
    }
    func read(
      _ name: String, _ description: String, _ subject: String, jobClass: String? = "build-ios",
      own: Bool? = true, presence: Bool = false, evidenceRosterContentHash: String? = nil, expect: String
    ) -> GrantVectorCase {
      GrantVectorCase(
        name: name, description: description, permission: "jobs.status.read", subject: subject,
        attributes: GrantVectorAttributes(jobClass: jobClass, nodeLabels: nil, own: own), presence: presence,
        evidenceRosterContentHash: evidenceRosterContentHash, at: now, expect: expect)
    }
    func run(
      _ name: String, _ description: String, _ subject: String, jobClass: String = "build-ios",
      labels: [String] = ["macos"], at: Int64 = now, expect: String
    ) -> GrantVectorCase {
      GrantVectorCase(
        name: name, description: description, permission: "node.jobs.run", subject: subject,
        attributes: GrantVectorAttributes(jobClass: jobClass, nodeLabels: labels, own: nil), presence: false,
        evidenceRosterContentHash: nil, at: at, expect: expect)
    }
    func submit(
      _ name: String, _ description: String, _ subject: String, tiers: [String]?, repos: [String]? = nil,
      labels: [String] = ["macos"], presence: Bool = false, expect: String
    ) -> GrantVectorCase {
      GrantVectorCase(
        name: name, description: description, permission: "jobs.submit", subject: subject,
        attributes: GrantVectorAttributes(jobClass: "build", nodeLabels: labels, tiers: tiers, repos: repos),
        presence: presence, evidenceRosterContentHash: nil, at: now, expect: expect)
    }
    func cancel(_ name: String, _ description: String, _ subject: String, own: Bool, expect: String)
      -> GrantVectorCase
    {
      GrantVectorCase(
        name: name, description: description, permission: "jobs.cancel", subject: subject,
        attributes: GrantVectorAttributes(jobClass: "build", own: own), presence: false,
        evidenceRosterContentHash: nil, at: now, expect: expect)
    }
    func invoke(_ name: String, _ description: String, _ subject: String, route: String?, expect: String)
      -> GrantVectorCase
    {
      GrantVectorCase(
        name: name, description: description, permission: "model.invoke", subject: subject,
        attributes: GrantVectorAttributes(route: route), presence: false, evidenceRosterContentHash: nil,
        at: now,
        expect: expect)
    }
    func holds(
      _ name: String, _ description: String, _ permission: String, _ subject: String, expect: String
    ) -> GrantVectorCase {
      GrantVectorCase(
        name: name, description: description, permission: permission, subject: subject, attributes: nil,
        presence: false, evidenceRosterContentHash: nil, at: now, expect: expect)
    }

    return GrantVectorFile(
      description: [
        "Grant evaluation vectors (docs/spec/grants.md). Build a roster from roles and identities; identities",
        "carry no keys, only their presence key's protection record. For each case, evaluate permission for",
        "subject at time at, with a presence signature by the subject when presence is true. The request's",
        "signatures were checked against the roster whose content hash is roster_content_hash, or",
        "evidence_roster_content_hash when present. With attributes, evaluate the request; without, ask",
        "whether the subject holds the permission whatever the scope. A request without route names no model",
        "route. tiers are the roster's tiers; attributes",
        "without tiers name no tier set, which a by-tier floor cannot evaluate.",
        "expect is \"allowed\" or a denial reason.",
      ].joined(separator: " "),
      rosterContentHash: String(repeating: "11", count: 32),
      tiers: [
        RosterTier(name: "routine", ceremony: .auto), RosterTier(name: "guarded", ceremony: .touch),
        RosterTier(name: "restricted", ceremony: .template), RosterTier(name: "release", ceremony: .deploy),
      ],
      roles: [
        RosterRole(
          name: "reader", builtin: false,
          grants: [grant("jobs.status.read", GrantScope(jobClasses: ["build-*"], own: true))]),
        RosterRole(
          name: "touch-reader", builtin: false, grants: [grant("jobs.status.read", GrantScope(), .device)]),
        RosterRole(
          name: "console-reader", builtin: false, grants: [grant("jobs.status.read", GrantScope(), .console)]),
        RosterRole(name: "canceler", builtin: false, grants: [grant("jobs.cancel", GrantScope(own: true))]),
        RosterRole(name: "vaulted", builtin: false, grants: [grant("jobs.cancel", GrantScope(), .vault)]),
        RosterRole(name: "submitter", builtin: false, grants: [grant("jobs.submit")]),
        RosterRole(
          name: "any-reader", builtin: false,
          grants: [grant("jobs.status.read", GrantScope(jobClasses: ["*"], own: true))]),
        RosterRole(
          name: "build-runner", builtin: false,
          grants: [grant("node.jobs.run", GrantScope(jobClasses: ["build"]))]),
        RosterRole(
          name: "split-runner", builtin: false,
          grants: [
            grant("node.jobs.run", GrantScope(jobClasses: ["build"], nodeLabels: ["linux"])),
            grant("node.jobs.run", GrantScope(jobClasses: ["test"], nodeLabels: ["macos"])),
          ]),
        RosterRole(
          name: "worker", builtin: true,
          grants: [grant("node.jobs.run"), grant("node.heartbeat"), grant("node.results.report")]),
        RosterRole(name: "tuner", builtin: false, grants: [grant("schedule.tuning.write")]),
        RosterRole(
          name: "tier-submitter", builtin: false,
          grants: [grant("jobs.submit", GrantScope(tiers: ["routine", "gu*"]))]),
        RosterRole(
          name: "repo-submitter", builtin: false,
          grants: [grant("jobs.submit", GrantScope(repos: ["github.com/acme/app", "github.com/tools/*"]))]),
        RosterRole(
          name: "mac-submitter", builtin: false,
          grants: [grant("jobs.submit", GrantScope(nodeLabels: ["macos"]))]),
        RosterRole(
          name: "touch-submitter", builtin: false, grants: [grant("jobs.submit", GrantScope(), .device)]),
        RosterRole(
          name: "model-user", builtin: false,
          grants: [grant("model.invoke", GrantScope(modelRoutes: ["fleet-*", "local"]))]),
        RosterRole(
          name: "usage-reader", builtin: false, grants: [grant("model.usage.read", GrantScope(own: true))]),
        RosterRole(
          name: "model-gateway", builtin: true,
          grants: [grant("node.model.serve"), grant("node.heartbeat"), grant("roster.read")]),
        RosterRole(name: "model-future", builtin: false, grants: [grant("model.invoke.batch")]),
      ],
      identities: [
        subject("alice", roles: ["reader"]),
        subject("bob", roles: ["touch-reader"]),
        subject(
          "carol", presence: KeyProtection(mldsa: .software, ecdsa: .software), roles: ["touch-reader"]),
        subject("dave", presence: nil, roles: ["touch-reader"]),
        subject("erin", roles: ["reader"], status: .suspended),
        subject("frank", roles: ["reader"], expires: now - 1),
        subject("grace", roles: ["canceler"]),
        subject("heidi", roles: ["vaulted"]),
        subject("ivan", roles: ["submitter"]),
        subject("judy", roles: ["reader", "touch-reader"]),
        subject(
          "kim", presence: KeyProtection(mldsa: .hardware, ecdsa: .software), roles: ["touch-reader"]),
        subject("liam", roles: ["reader"], expires: now),
        subject("mia", roles: ["any-reader"]),
        subject("console-1", .console, roles: ["console-reader"]),
        subject(
          "node-1", .node, presence: nil,
          bindings: [
            RoleBinding(
              role: "worker", scope: GrantScope(jobClasses: ["build-*"], nodeLabels: ["mac*"]), expires: nil)
          ]),
        subject(
          "node-2", .node, presence: nil,
          bindings: [RoleBinding(role: "worker", scope: nil, expires: now - 1)]),
        subject(
          "node-3", .node, presence: nil, bindings: [RoleBinding(role: "worker", scope: nil, expires: now)]),
        subject(
          "node-4", .node, presence: nil,
          bindings: [
            RoleBinding(role: "build-runner", scope: GrantScope(jobClasses: ["*"]), expires: nil)
          ]),
        subject("node-5", .node, presence: nil, roles: ["split-runner"]),
        subject("olivia", roles: ["tuner"]),
        subject(
          "pat", presence: KeyProtection(mldsa: .software, ecdsa: .software), roles: ["submitter"]),
        subject("quinn", roles: ["tier-submitter"]),
        subject(
          "rose",
          bindings: [
            RoleBinding(
              role: "submitter", scope: GrantScope(tiers: ["routine"], repos: ["github.com/acme/app"]),
              expires: nil)
          ]),
        subject("sam", roles: ["repo-submitter"]),
        subject("tara", roles: ["mac-submitter"]),
        subject("uma", roles: ["touch-submitter"]),
        subject("vera", roles: ["model-user"]),
        subject(
          "walt", .clientDevice,
          bindings: [
            RoleBinding(role: "model-user", scope: GrantScope(modelRoutes: ["fleet-small"]), expires: nil)
          ]),
        subject("xena", roles: ["model-future"]),
        subject("yara", roles: ["usage-reader"]),
        subject("gateway-1", .node, presence: nil, roles: ["model-gateway"]),
      ],
      cases: [
        read(
          "read-in-scope", "A class matching the build-* prefix, on the subject's own job.", "alice",
          expect: "allowed"),
        read(
          "read-other-class", "A class outside the grant's prefix.", "alice", jobClass: "deploy",
          expect: "out_of_scope"),
        read(
          "read-prefix-is-not-the-value", "build-* does not match build, which lacks the dash.", "alice",
          jobClass: "build", expect: "out_of_scope"),
        read(
          "read-not-own", "A grant restricted to own jobs, on someone else's.", "alice", own: false,
          expect: "out_of_scope"),
        read(
          "read-class-not-supplied", "A grant restricting job class, on a request naming none.", "alice",
          jobClass: nil, expect: "out_of_scope"),
        read(
          "read-without-presence", "A device grant with no presence signature.", "bob",
          expect: "presence_required"),
        read(
          "read-with-presence", "A device grant with the subject's presence signature.", "bob",
          presence: true, expect: "allowed"),
        read(
          "read-software-presence-key", "A presence signature by a key held wholly in software.", "carol",
          presence: true, expect: "presence_key_not_hardware"),
        read(
          "read-no-presence-key", "A presence claim by a subject with no presence key.", "dave",
          presence: true,
          expect: "presence_required"),
        read(
          "read-one-hardware-half",
          "A presence key with only its ML-DSA half in hardware: a composite signature needs both halves.",
          "kim", presence: true, expect: "allowed"),
        read(
          "read-lone-wildcard", "A lone * matches any class.", "mia", jobClass: "deploy", expect: "allowed"),
        read(
          "read-case-differs", "Matching is by bytes: Build-ios is not build-*.", "alice",
          jobClass: "Build-ios",
          expect: "out_of_scope"),
        read(
          "read-evidence-from-another-roster",
          "Signatures checked against another roster than the one evaluated.", "alice",
          evidenceRosterContentHash: String(repeating: "22", count: 32), expect: "evidence_roster_mismatch"),
        read("read-suspended", "A suspended subject.", "erin", expect: "subject_not_active"),
        read(
          "read-expires-at-now", "A subject counts through its expiry second.", "liam", expect: "allowed"),
        read("read-expired-subject", "A subject past its expiry.", "frank", expect: "subject_not_active"),
        read(
          "read-not-granted", "A subject whose roles do not grant the permission.", "grace",
          expect: "permission_not_granted"),
        read(
          "read-unknown-subject", "A subject the roster does not list.", "mallory", expect: "unknown_subject"),
        read(
          "read-second-grant-names-the-denial",
          "Only the device grant covers class deploy, so its unmet condition is the reason.", "judy",
          jobClass: "deploy", expect: "presence_required"),
        read(
          "read-any-grant-allows",
          "The unconditioned grant covers build-ios, whatever the device grant needs.",
          "judy", expect: "allowed"),
        read(
          "read-console-condition", "A console grant, which no remote request meets.", "console-1",
          presence: true, expect: "console_required"),
        GrantVectorCase(
          name: "cancel-vault-condition", description: "A vault grant, which no coordinator request meets.",
          permission: "jobs.cancel", subject: "heidi",
          attributes: GrantVectorAttributes(jobClass: "build", nodeLabels: nil, own: true), presence: true,
          evidenceRosterContentHash: nil, at: now, expect: "vault_approval_required"),
        GrantVectorCase(
          name: "submit-by-tier", description: "jobs.submit, whose condition is set by tier ceremonies.",
          permission: "jobs.submit", subject: "ivan",
          attributes: GrantVectorAttributes(
            jobClass: "build", nodeLabels: ["macos"], own: true, tiers: ["guarded"]),
          presence: true, evidenceRosterContentHash: nil, at: now, expect: "allowed"),
        run(
          "run-narrowed-in-scope", "A class and label inside the binding's narrowing.", "node-1",
          labels: ["arm64", "macos"], expect: "allowed"),
        run(
          "run-narrowed-class", "A class outside the binding's narrowing of an unrestricted grant.", "node-1",
          jobClass: "deploy", expect: "out_of_scope"),
        run(
          "run-narrowed-labels", "No node label inside the binding's narrowing.", "node-1", labels: ["linux"],
          expect: "out_of_scope"),
        run(
          "run-no-labels", "A node with no labels against a label restriction.", "node-1", labels: [],
          expect: "out_of_scope"),
        run(
          "run-expired-binding", "The only binding expired a second ago.", "node-2", expect: "binding_expired"
        ),
        run(
          "run-binding-last-second", "A binding counts through its expiry second.", "node-3",
          expect: "allowed"),
        run(
          "run-binding-after-expiry", "One second after the binding's expiry.", "node-3", at: now + 1,
          expect: "binding_expired"),
        run(
          "run-narrowing-cannot-widen",
          "A binding narrowing to * does not widen the role's build-only grant.",
          "node-4", jobClass: "deploy", expect: "out_of_scope"),
        run(
          "run-narrowing-to-any-keeps-the-grant", "The same binding, on the class the grant allows.",
          "node-4", jobClass: "build", expect: "allowed"),
        run(
          "run-grants-do-not-combine",
          "Class build from one grant and label macos from another: no single grant covers both.", "node-5",
          jobClass: "build", labels: ["macos"], expect: "out_of_scope"),
        run(
          "run-one-grant-covers", "Class test and label macos, both from the second grant.", "node-5",
          jobClass: "test", labels: ["macos"], expect: "allowed"),
        holds(
          "heartbeat-narrowing-not-applicable",
          "A narrowing on class and labels does not apply to a permission without those dimensions.",
          "node.heartbeat", "node-1", expect: "allowed"),
        holds(
          "holds-run", "Holding node.jobs.run, whatever the scope.", "node.jobs.run", "node-1",
          expect: "allowed"),
        holds(
          "holds-expired", "Holding through an expired binding only.", "node.results.report", "node-2",
          expect: "binding_expired"),
        holds(
          "holds-device-without-presence", "Holding needs the grant's condition met as well.",
          "jobs.status.read", "bob", expect: "presence_required"),
        holds(
          "floor-without-presence",
          "schedule.tuning.write granted with condition none: its device floor still needs presence.",
          "schedule.tuning.write", "olivia", expect: "presence_required"),
        GrantVectorCase(
          name: "floor-with-presence", description: "The same grant, with the subject's presence signature.",
          permission: "schedule.tuning.write", subject: "olivia", attributes: GrantVectorAttributes(),
          presence: true, evidenceRosterContentHash: nil, at: now, expect: "allowed"),
        submit(
          "submit-auto-tier", "An auto tier needs no condition.", "ivan", tiers: ["routine"],
          expect: "allowed"),
        submit(
          "submit-auto-tier-with-presence",
          "A presence signature an auto tier does not need changes nothing.",
          "ivan", tiers: ["routine"], presence: true, expect: "allowed"),
        submit(
          "submit-touch-tier-without-presence", "A touch tier needs the submitter's presence signature.",
          "ivan",
          tiers: ["guarded"], expect: "presence_required"),
        submit(
          "submit-touch-tier-software-presence-key",
          "A touch tier with a presence signature by a key held wholly in software.", "pat",
          tiers: ["guarded"],
          presence: true, expect: "presence_key_not_hardware"),
        submit(
          "submit-template-tier", "A template tier is refused for direct submission, touch or not.", "ivan",
          tiers: ["restricted"], presence: true, expect: "template_required"),
        submit(
          "submit-template-tier-without-presence", "The same tier without a presence signature.", "ivan",
          tiers: ["restricted"], expect: "template_required"),
        submit(
          "submit-deploy-tier", "A deploy tier is refused for direct submission, touch or not.", "ivan",
          tiers: ["release"], presence: true, expect: "template_required"),
        submit(
          "submit-deploy-tier-without-presence", "The same tier without a presence signature.", "ivan",
          tiers: ["release"], expect: "template_required"),
        submit(
          "submit-strictest-tier-wins", "An auto and a touch tier together need the touch.", "ivan",
          tiers: ["routine", "guarded"], expect: "presence_required"),
        submit(
          "submit-template-before-presence",
          "A touch and a template tier without presence: no touch can meet the template, so it is the reason.",
          "ivan", tiers: ["guarded", "restricted"], expect: "template_required"),
        submit(
          "submit-unknown-tier", "A tier the roster does not define.", "ivan", tiers: ["routine", "secret"],
          expect: "unknown_tier"),
        submit(
          "submit-no-tiers", "Naming no tier needs nothing beyond the grant.", "ivan", tiers: [],
          expect: "allowed"),
        submit(
          "submit-tiers-absent",
          "A request that does not say which tiers it names: the floor cannot be evaluated.",
          "ivan", tiers: nil, presence: true, expect: "condition_not_supported"),
        submit(
          "submit-grant-condition-joins-floor", "A device grant on an auto tier still needs the touch.",
          "uma",
          tiers: ["routine"], expect: "presence_required"),
        submit(
          "submit-tier-scope-exact", "A tier listed exactly in the grant.", "quinn", tiers: ["routine"],
          expect: "allowed"),
        submit(
          "submit-tier-scope-prefix", "A tier covered by the gu* prefix, with the touch it needs.", "quinn",
          tiers: ["routine", "guarded"], presence: true, expect: "allowed"),
        submit(
          "submit-tier-scope-outside", "One named tier outside the grant's list: every tier must be covered.",
          "quinn", tiers: ["routine", "restricted"], presence: true, expect: "out_of_scope"),
        submit(
          "submit-tier-scope-none-named", "A grant restricting tiers covers a job naming none.", "quinn",
          tiers: [], expect: "allowed"),
        submit(
          "submit-tier-binding-narrows", "A binding narrowing tiers to routine, on a guarded job.", "rose",
          tiers: ["guarded"], presence: true, expect: "out_of_scope"),
        submit(
          "submit-tier-binding-in-scope", "The same binding, on a routine job in its repo.", "rose",
          tiers: ["routine"], repos: ["github.com/acme/app"], expect: "allowed"),
        submit(
          "submit-repo-scope-exact", "A repo listed exactly in the grant.", "sam", tiers: [],
          repos: ["github.com/acme/app"], expect: "allowed"),
        submit(
          "submit-repo-scope-prefix", "A repo covered by the github.com/tools/ prefix.", "sam", tiers: [],
          repos: ["github.com/tools/lint", "github.com/acme/app"], expect: "allowed"),
        submit(
          "submit-repo-scope-outside", "One named repo outside the grant's list.", "sam", tiers: [],
          repos: ["github.com/acme/app", "github.com/evil/app"], expect: "out_of_scope"),
        submit(
          "submit-repo-scope-not-a-prefix", "An exact entry is not a prefix: github.com/acme/application.",
          "sam",
          tiers: [], repos: ["github.com/acme/application"], expect: "out_of_scope"),
        submit(
          "submit-repo-scope-none-named", "A grant restricting repos covers a job naming none.", "sam",
          tiers: [],
          repos: [], expect: "allowed"),
        submit(
          "submit-repo-scope-not-supplied", "A grant restricting repos, on a request that does not say.",
          "sam",
          tiers: [], expect: "out_of_scope"),
        submit(
          "submit-repo-binding-narrows", "A binding narrowing repos, on another repo.", "rose", tiers: [],
          repos: ["github.com/acme/other"], expect: "out_of_scope"),
        submit(
          "submit-labels-in-scope", "A job requesting a label the grant covers.", "tara", tiers: [],
          labels: ["macos"], expect: "allowed"),
        submit(
          "submit-no-labels", "A job requesting no labels is not covered by a label restriction.", "tara",
          tiers: [], labels: [], expect: "out_of_scope"),
        holds(
          "holds-submit", "Holding jobs.submit names no tiers, so its floor cannot be evaluated.",
          "jobs.submit",
          "ivan", expect: "condition_not_supported"),
        cancel("cancel-own", "A cancel of the subject's own job.", "grace", own: true, expect: "allowed"),
        cancel(
          "cancel-not-own", "A cancel of another submitter's job, under an own-only grant.", "grace",
          own: false,
          expect: "out_of_scope"),
        invoke(
          "invoke-route-exact", "A route listed exactly in the grant.", "vera", route: "local",
          expect: "allowed"),
        invoke(
          "invoke-route-prefix", "A route covered by the fleet-* prefix.", "vera", route: "fleet-large",
          expect: "allowed"),
        invoke(
          "invoke-route-outside", "An exact entry is not a prefix: local-large.", "vera",
          route: "local-large",
          expect: "out_of_scope"),
        invoke(
          "invoke-route-prefix-is-not-the-value", "fleet-* does not match fleet, which lacks the dash.",
          "vera",
          route: "fleet", expect: "out_of_scope"),
        invoke(
          "invoke-route-not-supplied", "A grant restricting routes, on a request naming none.", "vera",
          route: nil,
          expect: "out_of_scope"),
        invoke(
          "invoke-binding-narrows-routes", "A binding narrowing the routes to fleet-small, on fleet-large.",
          "walt",
          route: "fleet-large", expect: "out_of_scope"),
        invoke(
          "invoke-binding-in-scope", "The same binding, on fleet-small.", "walt", route: "fleet-small",
          expect: "allowed"),
        invoke(
          "invoke-unknown-permission",
          "A grant of model.invoke.batch, a permission the catalog does not have: it never matches model.invoke.",
          "xena", route: "local", expect: "permission_not_granted"),
        holds(
          "holds-serve", "A gateway holds node.model.serve.", "node.model.serve", "gateway-1",
          expect: "allowed"),
        holds(
          "serve-is-not-invoke", "node.model.serve satisfies no other permission.", "model.invoke",
          "gateway-1",
          expect: "permission_not_granted"),
        GrantVectorCase(
          name: "usage-read-own",
          description: "model.usage.read restricted to own, on the subject's own usage.",
          permission: "model.usage.read", subject: "yara", attributes: GrantVectorAttributes(own: true),
          presence: false, evidenceRosterContentHash: nil, at: now, expect: "allowed"),
        GrantVectorCase(
          name: "usage-read-not-own", description: "The same grant, on another identity's usage.",
          permission: "model.usage.read", subject: "yara", attributes: GrantVectorAttributes(own: false),
          presence: false, evidenceRosterContentHash: nil, at: now, expect: "out_of_scope"),
      ])
  }
}

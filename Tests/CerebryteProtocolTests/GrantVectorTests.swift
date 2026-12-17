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
  var roles: [RosterRole]
  var identities: [GrantVectorIdentity]
  var cases: [GrantVectorCase]

  enum CodingKeys: String, CodingKey {
    case description
    case rosterContentHash = "roster_content_hash"
    case roles, identities, cases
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
        minimumSuite: 1, tiers: [], roles: roles, identities: identities.map(\.rosterIdentity),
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
              own: attributes.own),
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

  enum CodingKeys: String, CodingKey {
    case jobClass = "job_class"
    case nodeLabels = "node_labels"
    case own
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
        "whether the subject holds the permission whatever the scope.",
        "expect is \"allowed\" or a denial reason.",
      ].joined(separator: " "),
      rosterContentHash: String(repeating: "11", count: 32),
      roles: [
        RosterRole(
          name: "reader", builtin: false,
          grants: [grant("jobs.status.read", GrantScope(jobClasses: ["build-*"], own: true))]),
        RosterRole(
          name: "touch-reader", builtin: false, grants: [grant("jobs.status.read", GrantScope(), .device)]),
        RosterRole(
          name: "console-reader", builtin: false, grants: [grant("jobs.status.read", GrantScope(), .console)]),
        RosterRole(name: "canceller", builtin: false, grants: [grant("jobs.cancel", GrantScope(own: true))]),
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
      ],
      identities: [
        subject("alice", roles: ["reader"]),
        subject("bob", roles: ["touch-reader"]),
        subject(
          "carol", presence: KeyProtection(mldsa: .software, ecdsa: .software), roles: ["touch-reader"]),
        subject("dave", presence: nil, roles: ["touch-reader"]),
        subject("erin", roles: ["reader"], status: .suspended),
        subject("frank", roles: ["reader"], expires: now - 1),
        subject("grace", roles: ["canceller"]),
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
          attributes: GrantVectorAttributes(jobClass: "build", nodeLabels: ["macos"], own: true),
          presence: true, evidenceRosterContentHash: nil, at: now, expect: "condition_not_supported"),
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
      ])
  }
}

import CerebryteProtocol
import Foundation
import Testing

// Gateway sign-in vectors (spec/vectors/gateway-sign-in.json): sign-ins a coordinator checks against a production
// roster, each case with a fresh replay store. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func gatewaySignInVectorsVerifyAsSpecified() throws {
  #expect(try GatewaySignInVectorFile.load().mismatches() == [])
}

/// Every reason a coordinator can reach from a vector has one. The replay store's own failures need a failing store,
/// a commit through another verifier is an API misuse, a sign-in is never checked as a repeat, so `not_recorded`
/// never arises, and the structural signed-object reasons are the signed-object vectors'.
@Test(.timeLimit(.minutes(1))) func gatewaySignInVectorsCoverEveryReachableRejection() throws {
  let file = try GatewaySignInVectorFile.load()
  let expected = Set(file.cases.flatMap(\.steps).map(\.expect))
  let elsewhere: [GatewaySignInRejection] = [
    .replayStoreUnavailable, .notRecorded, .checkedByAnotherVerifier, .unsupportedProtocolVersion,
    .protocolVersionBelowFloor, .signerListMismatch, .unknownSuite, .suiteBelowFloor,
    .unsupportedSignerReference,
  ].map(GatewaySignInRejection.object)
  for reason in everyGatewaySignInRejection where !elsewhere.contains(reason) {
    #expect(expected.contains(reason.reason), "no vector for \(reason.reason)")
  }
  #expect(expected.contains("accepted"))
  #expect(
    file.cases.contains { $0.steps.map(\.expect) == ["accepted", "replayed"] },
    "no vector refuses a copy of an accepted sign-in")
}

/// Every rejection: each signed-object and body reason, each denial the serving permission can meet, and each other
/// case once. `node.model.serve` has no floor, scope or condition, and the signer passed the signed-object checks of
/// its standing, so of the evaluator's denials only these two remain. `ordinal` is an exhaustive switch, so a case
/// added to ``GatewaySignInRejection`` stops the build until it has an ordinal. Give it the next one and widen the
/// range the test below expects, and that test fails until the case is listed here.
let everyGatewaySignInRejection: [GatewaySignInRejection] =
  SignedObjectRejection.allCases.map(GatewaySignInRejection.object)
  + StrictJSONBodyError.allCases.map(GatewaySignInRejection.body) + [
    .signersNotAuthorized, .bodyTooLarge, .invalidBody, .wrongIdentityKind, .vaultNodeServes,
    .permissionDenied(.permissionNotGranted), .permissionDenied(.bindingExpired),
  ]

private func ordinal(_ rejection: GatewaySignInRejection) -> Int {
  switch rejection {
  case .object: 0
  case .body: 1
  case .signersNotAuthorized: 2
  case .bodyTooLarge: 3
  case .invalidBody: 4
  case .wrongIdentityKind: 5
  case .vaultNodeServes: 6
  case .permissionDenied: 7
  }
}

@Test(.timeLimit(.minutes(1))) func everyGatewaySignInRejectionIsListed() {
  #expect(Set(everyGatewaySignInRejection.map(ordinal)) == Set(0...7))
  #expect(Set(everyGatewaySignInRejection.map(\.reason)).count == everyGatewaySignInRejection.count)
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeGatewaySignInVectors() throws {
  try writeVectors(try GatewaySignInVectorGenerator().file(), to: GatewaySignInVectorFile.url)
}

// MARK: - File format

struct GatewaySignInVectorFile: VectorDocument {
  static let url = vectorURL("gateway-sign-in.json")

  var description: String
  var verifier: GatewaySignInVectorVerifier
  /// Sign-ins and rosters, base64, by name.
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> GatewaySignInVectorFile { try load(from: url) }

  func withoutKeys() -> GatewaySignInVectorFile {
    var copy = self
    copy.verifier.genesisAnchor.vaultNodeKey = ""
    copy.verifier.genesisAnchor.consolePresenceKey = ""
    return copy
  }

  func mismatches() throws -> [String] {
    let clock = ManualClock(verifier.now)
    let rosterVerifier = RosterVerifier(
      fleetID: verifier.fleetID, audiences: [RosterVerifier.audience],
      trust: .production(
        genesisAnchor: GenesisAnchor(
          vaultNode: verifier.genesisAnchor.vaultNode,
          vaultNodeKey: try publicKey(base64: verifier.genesisAnchor.vaultNodeKey),
          console: verifier.genesisAnchor.console,
          consolePresenceKey: try publicKey(base64: verifier.genesisAnchor.consolePresenceKey))),
      consoleOnlyPermissions: Set(verifier.consoleOnlyPermissions), clock: clock,
      replayStore: InMemoryReplayStore(),
      engineVersion: try #require(SemanticVersion(unnamedVectorEngineVersion)))
    var current: VerifiedRoster?
    for name in verifier.rosters {
      current = try rosterVerifier.verify(
        try object(name), current: current, highestEpochSeen: current?.document.epoch ?? 0)
    }
    guard let current else { throw VectorError(description: "no roster") }
    var found: [String] = []
    for vectorCase in cases {
      let coordinator = GatewaySignInVerifier(clock: clock, replayStore: InMemoryReplayStore())
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        let result: String
        var contentHash: String?
        var servesUntil: VectorServesUntil?
        do {
          let checked = try coordinator.check(
            encoded, current: current, highestEpochSeen: current.document.epoch)
          let verified = try coordinator.commit(checked)
          result = "accepted"
          contentHash = checked.object.contentHash.hex
          servesUntil = VectorServesUntil(verified.servesUntil)
        } catch {
          result = error.reason
        }
        if result != step.expect || contentHash != step.contentHash || servesUntil != step.servesUntil {
          func shown(_ result: String, _ until: VectorServesUntil?) -> String {
            until.map { "\(result), \($0)" } ?? result
          }
          found.append(
            "\(vectorCase.name) step \(index): expected \(shown(step.expect, step.servesUntil)), "
              + "got \(shown(result, servesUntil))")
        }
      }
    }
    return found
  }
}

/// An accepted step's `serves_until`: Unix seconds, or `null` for a signer that serves without a limit. A refused
/// step has none.
enum VectorServesUntil: Codable, Equatable, CustomStringConvertible {
  case never
  case at(Int64)

  init(_ seconds: Int64?) { self = seconds.map(Self.at) ?? .never }

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    self = container.decodeNil() ? .never : .at(try container.decode(Int64.self))
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .never: try container.encodeNil()
    case .at(let seconds): try container.encode(seconds)
    }
  }

  var description: String {
    switch self {
    case .never: "serving without a limit"
    case .at(let seconds): "serving until \(seconds)"
    }
  }
}

extension KeyedDecodingContainer {
  /// A `serves_until` of `null` is ``VectorServesUntil/never``, not a missing member: the decoding that
  /// `VectorStep` derives takes this overload, so an accepted step without the member fails to match.
  func decodeIfPresent(_ type: VectorServesUntil.Type, forKey key: Key) throws -> VectorServesUntil? {
    contains(key) ? try decode(type, forKey: key) : nil
  }
}

struct GatewaySignInVectorVerifier: Codable {
  var fleetID: UUID
  /// The audience every sign-in must name.
  var audience: String
  var now: Int64
  var maximumLifetime: Int64
  var maximumBodyBytes: Int
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  /// Names of roster objects, accepted in order against the genesis anchor; the last is current.
  var rosters: [String]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audience, now
    case maximumLifetime = "maximum_lifetime"
    case maximumBodyBytes = "maximum_body_bytes"
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case rosters
  }
}

// MARK: - Generator

/// Builds the gateway sign-in vectors with throwaway keys; only public keys are written out.
struct GatewaySignInVectorGenerator {
  static let modelBody = #"{"service":"model"}"#

  let fleet: RosterFixture
  let gatewayKey: SoftwareCompositeSigningKey
  let gatewayPresence: SoftwareCompositeSigningKey
  let suspendedKey: SoftwareCompositeSigningKey
  let expiredKey: SoftwareCompositeSigningKey
  let lapsedKey: SoftwareCompositeSigningKey
  let stranger: SoftwareCompositeSigningKey
  /// One for each of ``servingTimes``, in order.
  let servingKeys: [SoftwareCompositeSigningKey]
  let now = Fixture.now

  init() throws {
    fleet = try RosterFixture(keys: .fresh)
    gatewayKey = try SoftwareCompositeSigningKey()
    gatewayPresence = try SoftwareCompositeSigningKey()
    suspendedKey = try SoftwareCompositeSigningKey()
    expiredKey = try SoftwareCompositeSigningKey()
    lapsedKey = try SoftwareCompositeSigningKey()
    stranger = try SoftwareCompositeSigningKey()
    servingKeys = try Self.servingTimes.map { _ in try SoftwareCompositeSigningKey() }
  }

  /// A gateway whose sign-in passes, and the last second it serves, written out rather than computed: the latest
  /// expiry of its bindings to a role granting node.model.serve, capped by its own expiry.
  struct ServingTime {
    var id: String
    var description: String
    /// Role and expiry. `model-gateway` and `model-standby` grant node.model.serve; `worker` does not.
    var bindings: [(role: String, expires: Int64?)]
    var expires: Int64?
    var servesUntil: Int64?
  }

  static var servingTimes: [ServingTime] {
    let now = Fixture.now
    return [
      ServingTime(
        id: "gateway-binding-expires", description: "Its serving binding expires in 600 seconds.",
        bindings: [("model-gateway", now + 600)], servesUntil: now + 600),
      ServingTime(
        id: "gateway-signer-first",
        description:
          "Its serving binding expires in 600 seconds, and it itself in 300: its own expiry caps it.",
        bindings: [("model-gateway", now + 600)], expires: now + 300, servesUntil: now + 300),
      ServingTime(
        id: "gateway-signer-only",
        description: "Its serving binding never expires, and it itself expires in 300 seconds.",
        bindings: [("model-gateway", nil)], expires: now + 300, servesUntil: now + 300),
      ServingTime(
        id: "gateway-same-expiry",
        description: "Its serving binding and it itself both expire in 600 seconds.",
        bindings: [("model-gateway", now + 600)], expires: now + 600, servesUntil: now + 600),
      ServingTime(
        id: "gateway-latest-binding",
        description: "Serving bindings that expire in 300 and in 900 seconds: the later counts.",
        bindings: [("model-gateway", now + 300), ("model-standby", now + 900)], servesUntil: now + 900),
      ServingTime(
        id: "gateway-latest-capped",
        description: "Serving bindings that expire in 300 and in 900 seconds, and it itself in 600.",
        bindings: [("model-gateway", now + 300), ("model-standby", now + 900)], expires: now + 600,
        servesUntil: now + 600),
      ServingTime(
        id: "gateway-unlimited-binding",
        description: "A serving binding that expires in 300 seconds, and one that never expires.",
        bindings: [("model-gateway", now + 300), ("model-standby", nil)], servesUntil: nil),
      ServingTime(
        id: "gateway-other-role",
        description:
          "A serving binding that expires in 300 seconds, and a worker binding that never expires, which serves "
          + "nothing.",
        bindings: [("model-gateway", now + 300), ("worker", nil)], servesUntil: now + 300),
      ServingTime(
        id: "gateway-other-role-expires",
        description:
          "A serving binding that never expires, and a worker binding that expires in 300 seconds.",
        bindings: [("model-gateway", nil), ("worker", now + 300)], servesUntil: nil),
    ]
  }

  /// The fixture's genesis with the built-in gateway role and a model-standby role that also grants
  /// node.model.serve; gateway-1 bound to the first, with a presence key; three nodes bound to it that cannot sign
  /// in: one suspended, one that expired 30 seconds before now, and one whose binding did; and the gateways of
  /// ``servingTimes``.
  func roster() throws -> RosterDocument {
    var roster = withGateway(try fleet.genesis(), key: gatewayKey)
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    let index = try #require(roster.identities.firstIndex { $0.id == "gateway-1" })
    roster.identities[index].presenceKey = RosterPublicKey(
      publicKey: gatewayPresence.publicKey.rawRepresentation, protection: hardware)
    func gateway(
      _ id: String, _ key: SoftwareCompositeSigningKey, status: IdentityStatus = .active,
      expires: Int64? = nil,
      bindingExpires: Int64? = nil
    ) -> RosterIdentity {
      var gateway = roster.identities[index]
      gateway.id = id
      gateway.identityKey.publicKey = key.publicKey.rawRepresentation
      gateway.presenceKey = nil
      gateway.bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: bindingExpires)]
      gateway.status = status
      gateway.expires = expires
      return gateway
    }
    roster.identities += [
      gateway("gateway-suspended", suspendedKey, status: .suspended),
      gateway("gateway-expired", expiredKey, expires: now - 30),
      gateway("gateway-lapsed", lapsedKey, bindingExpires: now - 30),
    ]
    roster.roles.append(
      RosterRole(
        name: "model-standby", builtin: false,
        grants: [Grant(permission: "node.model.serve", scope: GrantScope(), condition: .none)]))
    for (time, key) in zip(Self.servingTimes, servingKeys) {
      var serving = gateway(time.id, key, expires: time.expires)
      serving.bindings = time.bindings.map { RoleBinding(role: $0.role, scope: nil, expires: $0.expires) }
      roster.identities.append(serving)
    }
    return roster
  }

  /// A sign-in by gateway-1 unless `signers` says otherwise.
  private func signIn(
    signers: [ObjectSigner]? = nil, body: String = Self.modelBody, issuedAt: Int64? = nil,
    lifetime: Int64 = 120,
    audience: String = GatewaySignIn.audience, fleetID: UUID = Fixture.fleet, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1, type: ObjectType = .gatewaySignIn
  ) throws -> SignedObject {
    let signers = signers ?? [.identity(.rosterKey("gateway-1"), gatewayKey)]
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: SignedObjectHeader.newUniqueID(), issuedAt: issued, expiresAt: issued + lifetime,
      epoch: epoch,
      rosterVersion: rosterVersion, signer: signers[0].reference,
      presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    return try SignedObject.sign(header: header, body: Data(body.utf8), signers: signers)
  }

  func file() throws -> GatewaySignInVectorFile {
    let objects = VectorObjects()
    let rosterObject = try fleet.signedByVaultAndConsole(try roster(), rosterVersion: 0)
    func by(_ id: String, _ key: SoftwareCompositeSigningKey, body: String = Self.modelBody) throws -> Data {
      try signIn(signers: [.identity(.rosterKey(id), key)], body: body).encoded
    }
    func withBody(_ body: String) throws -> Data { try signIn(body: body).encoded }
    /// An accepted step gives the last second its signer serves: gateway-1 serves without a limit.
    func step(_ name: String, _ encoded: Data, _ expect: String, until servesUntil: Int64? = nil) throws
      -> VectorStep
    {
      var step = try objects.step(name, encoded, expect)
      if expect == "accepted" { step.servesUntil = VectorServesUntil(servesUntil) }
      return step
    }
    func single(
      _ name: String, _ description: String, _ encoded: Data, _ expect: String,
      until servesUntil: Int64? = nil
    ) throws -> VectorCase {
      VectorCase(
        name: name, description: description, steps: [try step(name, encoded, expect, until: servesUntil)])
    }
    func padded(to size: Int) -> String {
      #"{"service":"model""# + String(repeating: " ", count: size - Self.modelBody.utf8.count) + "}"
    }
    let first = try signIn()
    let valid = first.encoded
    let slot = first.signatures[0]
    let mirrored = reframe(
      first,
      signatures: [
        SignatureSlot(
          signer: slot.signer, role: slot.role,
          signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
      ])
    let altered = try replacing(
      Data(Self.modelBody.utf8), with: Data(#"{"service":"vault"}"#.utf8), in: valid)
    let withPresence: [ObjectSigner] = [
      .identity(.rosterKey("gateway-1"), gatewayKey), .presence(.rosterKey("gateway-1"), gatewayPresence),
    ]

    let cases = [
      try single("accepted", "By gateway-1, a node bound to the model-gateway role.", valid, "accepted"),
      VectorCase(
        name: "replayed",
        description: "The same sign-in twice: the copy is refused, never answered as a repeat.",
        steps: [
          try step("accepted", valid, "accepted"), try step("accepted", valid, "replayed"),
        ]
      ),
      VectorCase(
        name: "mirrored-copy",
        description:
          "The sign-in, then with its ECDSA half mirrored: a copy, since signature bytes are never compared.",
        steps: [
          try step("accepted", valid, "accepted"), try step("mirrored", mirrored, "replayed"),
        ]),
      VectorCase(
        name: "another-sign-in",
        description: "The sign-in, then another gateway-1 signed with a fresh unique id: both pass.",
        steps: [
          try step("accepted", valid, "accepted"), try step("another", try signIn().encoded, "accepted"),
        ]),
      try single(
        "presence-signed", "By gateway-1's identity key and its presence key.",
        try signIn(signers: withPresence).encoded, "signers_not_authorized"),
      try single(
        "by-a-device", "By the laptop, an operator device.", try by("laptop", fleet.operatorKey),
        "wrong_identity_kind"),
      try single(
        "by-a-console", "By console-1, with its identity key.", try by("console-1", fleet.console),
        "wrong_identity_kind"),
      try single(
        "by-the-vault-node",
        "By vault-1, a node named in vault_nodes, which holds no role: refused before its permission is looked at.",
        try by("vault-1", fleet.vaultNode), "vault_node_serves"),
      try single(
        "by-a-node-not-serving", "By worker-1, a node without node.model.serve.",
        try by("worker-1", fleet.worker),
        "permission_not_granted"),
      try single(
        "binding-expired", "By gateway-lapsed, whose model-gateway binding expired 30 seconds ago.",
        try by("gateway-lapsed", lapsedKey), "binding_expired"),
      try single(
        "suspended-signer", "By gateway-suspended, which is suspended.",
        try by("gateway-suspended", suspendedKey),
        "signer_not_active"),
      try single(
        "expired-signer", "By gateway-expired, which expired 30 seconds ago.",
        try by("gateway-expired", expiredKey),
        "signer_expired"),
      try single(
        "whitespace", "The body with whitespace around its tokens.",
        try withBody(#"{ "service" : "model" }"#),
        "accepted"),
      try single(
        "escaped-value", #"The service written "mod\u0065l": the value with escapes resolved."#,
        try withBody(#"{"service":"mod\u0065l"}"#), "accepted"),
      try single(
        "escaped-member-name", #"The member name written "servic\u0065": the name with escapes resolved."#,
        try withBody(#"{"servic\u0065":"model"}"#), "accepted"),
      try single(
        "other-service", #"service "vault"."#, try withBody(#"{"service":"vault"}"#), "invalid_body"),
      try single(
        "empty-service", #"service "", the empty string."#, try withBody(#"{"service":""}"#), "invalid_body"),
      try single("missing-member", "The empty object.", try withBody("{}"), "malformed_body"),
      try single("null-member", "service null.", try withBody(#"{"service":null}"#), "malformed_body"),
      try single("number-value", "service 1.", try withBody(#"{"service":1}"#), "malformed_body"),
      try single("not-an-object", #"The array ["model"]."#, try withBody(#"["model"]"#), "malformed_body"),
      try single(
        "unknown-member", "A note member beside service.", try withBody(#"{"service":"model","note":"x"}"#),
        "unknown_field"),
      try single(
        "duplicate-member-name", "service twice.", try withBody(#"{"service":"model","service":"model"}"#),
        "duplicate_member_name"),
      try single(
        "non-ascii-member-name", "A member name, after escapes, outside ASCII.",
        try withBody(#"{"service":"model","\u00e9":1}"#), "non_ascii_member_name"),
      try single(
        "non-integer-number", "A member holding 1.5, refused by the scan before the member is.",
        try withBody(#"{"service":"model","n":1.5}"#), "non_integer_number"),
      try single(
        "body-1-kib", "The body padded with spaces to 1024 bytes.", try withBody(padded(to: 1_024)),
        "accepted"),
      try single(
        "body-over-1-kib", "The body padded with spaces to 1025 bytes.", try withBody(padded(to: 1_025)),
        "body_too_large"),
      try single(
        "body-altered",
        #"The accepted sign-in with its body changed to {"service":"vault"} after signing: the signatures still "#
          + "verify, but the body no longer matches its digest.", altered, "body_digest_mismatch"),
      try single(
        "wrong-audience", "Audience fleet rather than coordinator.", try signIn(audience: "fleet").encoded,
        "wrong_audience"),
      try single(
        "wrong-fleet", "Another fleet's id.", try signIn(fleetID: Fixture.otherFleet).encoded, "wrong_fleet"),
      try single(
        "stale-epoch", "Epoch 0, below the highest seen.", try signIn(epoch: 0).encoded, "stale_epoch"),
      try single(
        "lifetime-120", "Expires 120 seconds after it was issued.", try signIn(lifetime: 120).encoded,
        "accepted"),
      try single(
        "lifetime-121", "Expires 121 seconds after it was issued.", try signIn(lifetime: 121).encoded,
        "lifetime_too_long"),
      try single(
        "expired", "Issued 241 seconds ago for 120 seconds: past its expiry and the clock tolerance.",
        try signIn(issuedAt: now - 241).encoded, "expired"),
      try single(
        "not-yet-valid", "Issued 121 seconds from now.", try signIn(issuedAt: now + 121).encoded,
        "not_yet_valid"),
      try single(
        "newer-roster", "Names roster version 2, which the coordinator does not hold.",
        try signIn(rosterVersion: 2).encoded, "roster_stale"),
      try single(
        "development-key", "By the development key, which a roster never resolves.",
        try signIn(signers: [.identity(.developmentKey, fleet.developmentKey)]).encoded,
        "development_signer_not_accepted"),
      try single(
        "unknown-signer", "By an identity the roster does not list.", try by("ghost", stranger),
        "unknown_signer"),
      try single(
        "forged", "Under gateway-1's label by a key the roster does not hold.", try by("gateway-1", stranger),
        "invalid_signature"),
      try single(
        "wrong-type", "A session-hello object type with a sign-in body.",
        try signIn(type: .sessionHello).encoded,
        "unexpected_object_type"),
      try single(
        "presence-by-another", "By gateway-1, with the console's presence signature.",
        try signIn(signers: [
          .identity(.rosterKey("gateway-1"), gatewayKey),
          .presence(.rosterKey("console-1"), fleet.consolePresence),
        ]).encoded, "presence_signer_mismatch"),
      try single(
        "truncated", "The accepted sign-in less its last byte.", Data(valid.dropLast()), "malformed"),
      try single(
        "expired-by-a-device", "By the laptop, expired: the signed-object checks come first.",
        try signIn(signers: [.identity(.rosterKey("laptop"), fleet.operatorKey)], issuedAt: now - 241)
          .encoded,
        "expired"),
      try single(
        "presence-signed-other-service",
        "Presence-signed, with service vault: the signers come before the body.",
        try signIn(signers: withPresence, body: #"{"service":"vault"}"#).encoded, "signers_not_authorized"),
      try single(
        "device-other-service", "By the laptop, with service vault: the body comes before the signer's kind.",
        try by("laptop", fleet.operatorKey, body: #"{"service":"vault"}"#), "invalid_body"),
      try single(
        "vault-node-other-service", "By vault-1, with service vault: the body comes before vault_nodes.",
        try by("vault-1", fleet.vaultNode, body: #"{"service":"vault"}"#), "invalid_body"),
      try single(
        "node-not-serving-other-service",
        "By worker-1, a node without node.model.serve, with service vault: the body comes before the permission.",
        try by("worker-1", fleet.worker, body: #"{"service":"vault"}"#), "invalid_body"),
      try single(
        "body-over-1-kib-not-json",
        "A body of 1025 bytes that is not JSON: its size comes before parsing it.",
        try withBody(String(repeating: "x", count: 1_025)), "body_too_large"),
    ]
    let servingCases = try zip(Self.servingTimes, servingKeys).map { time, key in
      try single(
        "serves-until-" + time.id.dropFirst("gateway-".count), "By \(time.id). \(time.description)",
        try by(time.id, key), "accepted", until: time.servesUntil)
    }
    var named = objects.byName
    named["roster-1"] = rosterObject.base64EncodedString()
    return GatewaySignInVectorFile(
      description: [
        "Gateway sign-in vectors (docs/spec/link.md). The rosters in the verifier block are accepted in order",
        "against its genesis anchor at now; the last is current, and its epoch is the highest seen. Each case",
        "runs at now with a fresh replay store. Each step names a base64 sign-in in objects, checked by a",
        "coordinator and, when it passes, recorded against replay: accepted, with its content_hash and",
        "serves_until, the last second its signer serves in Unix seconds, or null when it serves without a limit.",
        "Anything else is the reason it is refused for. Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: GatewaySignInVectorVerifier(
        fleetID: Fixture.fleet, audience: GatewaySignIn.audience, now: now,
        maximumLifetime: GatewaySignIn.maximumLifetime, maximumBodyBytes: GatewaySignIn.maximumBodySize,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        rosters: ["roster-1"]),
      objects: named, cases: cases + servingCases)
  }
}

/// `encoded` with its one occurrence of `old` replaced by `new`, of the same length, and nothing else changed.
private func replacing(_ old: Data, with new: Data, in encoded: Data) throws -> Data {
  guard let range = encoded.range(of: old), encoded[range.upperBound...].range(of: old) == nil else {
    throw VectorError(description: "not exactly one occurrence")
  }
  var replaced = encoded
  replaced.replaceSubrange(range, with: new)
  return replaced
}

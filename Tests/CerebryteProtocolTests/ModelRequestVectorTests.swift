import CerebryteProtocol
import Foundation
import Testing

// Model request vectors (spec/vectors/model-request.json): start bodies a gateway checks against a production
// roster, each case with a fresh replay store and journal. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1))) func modelRequestVectorsVerifyAsSpecified() throws {
  #expect(try ModelRequestVectorFile.load().mismatches() == [])
}

/// Every reason a gateway can reach from a vector has one. The replay store's own failures need a failing store, and
/// a commit through another verifier is an API misuse; the structural signed-object reasons are the signed-object
/// vectors', except `body_digest_mismatch`, which an altered `max_cost` reaches.
@Test(.timeLimit(.minutes(1))) func modelRequestVectorsCoverEveryReachableRejection() throws {
  let file = try ModelRequestVectorFile.load()
  let expected = Set(file.cases.flatMap(\.steps).map(\.expect))
  let elsewhere: [ModelRequestRejection] = [
    .replayStoreUnavailable, .notRecorded, .checkedByAnotherVerifier, .unsupportedProtocolVersion,
    .protocolVersionBelowFloor, .signerListMismatch, .unknownSuite, .suiteBelowFloor,
    .unsupportedSignerReference,
  ].map(ModelRequestRejection.object)
  for reason in everyModelRequestRejection where !elsewhere.contains(reason) {
    #expect(expected.contains(reason.reason), "no vector for \(reason.reason)")
  }
  #expect(expected.isSuperset(of: ["accepted", "repeat"]))
  #expect(file.cases.flatMap(\.steps).contains { $0.reservation != nil && $0.expect == "max_cost_exceeded" })
  #expect(file.cases.flatMap(\.steps).contains { $0.peer != nil && $0.expect == "signer_not_peer" })
}

/// Every rejection: each signed-object and body reason, and each other case once. `ordinal` is an exhaustive switch,
/// so a case added to ``ModelRequestRejection`` stops the build until it has the next ordinal, and the test below
/// fails until it is listed here.
let everyModelRequestRejection: [ModelRequestRejection] =
  SignedObjectRejection.allCases.map(ModelRequestRejection.object)
  + StrictJSONBodyError.allCases.map(ModelRequestRejection.body) + [
    .bodyTooLarge, .invalidBody, .requestDigestMismatch, .signerNotPeer,
    .maxCostExceeded(reservation: 1),
  ]

private func ordinal(_ rejection: ModelRequestRejection) -> Int {
  switch rejection {
  case .object: 0
  case .body: 1
  case .bodyTooLarge: 2
  case .invalidBody: 3
  case .requestDigestMismatch: 4
  case .signerNotPeer: 5
  case .maxCostExceeded: 6
  }
}

@Test(.timeLimit(.minutes(1))) func everyModelRequestRejectionIsListed() {
  #expect(Set(everyModelRequestRejection.map(ordinal)) == Set(0...6))
  #expect(Set(everyModelRequestRejection.map(\.reason)).count == everyModelRequestRejection.count)
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeModelRequestVectors() throws {
  try writeVectors(try ModelRequestVectorGenerator().file(), to: ModelRequestVectorFile.url)
}

// MARK: - File format

struct ModelRequestVectorFile: VectorDocument {
  static let url = vectorURL("model-request.json")

  var description: String
  var verifier: ModelRequestVectorVerifier
  /// Start bodies, base64, by name.
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> ModelRequestVectorFile { try load(from: url) }

  func withoutKeys() -> ModelRequestVectorFile {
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
      let gateway = ModelRequestVerifier(
        gatewayID: verifier.gatewayID, clock: clock, replayStore: InMemoryReplayStore())
      var journal: [ReplayKey: Data] = [:]
      for (index, step) in vectorCase.steps.enumerated() {
        let outcome = Self.run(
          try object(step.object), gateway, peer: step.peer ?? verifier.peer,
          reservation: step.reservation ?? 0,
          current: current, journal: &journal)
        if outcome.result != step.expect || outcome.contentHash != step.contentHash {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(outcome.result)")
        }
      }
    }
    return found
  }

  /// A gateway's handling of one start body: a new request committed with the reservation and journaled, a repeat
  /// answered when the journal holds its request with the same content hash, or the reason it is refused for.
  private static func run(
    _ start: Data, _ gateway: ModelRequestVerifier, peer: String, reservation: UInt64,
    current: VerifiedRoster,
    journal: inout [ReplayKey: Data]
  ) -> (result: String, contentHash: String?) {
    do {
      switch try gateway.check(start, peer: peer, current: current, highestEpochSeen: current.document.epoch)
      {
      case .new(let checked):
        let request = try gateway.commit(checked, reservation: reservation)
        let header = request.object.header
        journal[ReplayKey(signer: header.signer, uniqueID: header.uniqueID)] = request.object.contentHash
        return ("accepted", request.object.contentHash.hex)
      case .repeat(let repeated):
        try repeated.confirm(
          againstRecorded: journal[
            ReplayKey(signer: .rosterKey(repeated.signer), uniqueID: repeated.uniqueID)])
        return ("repeat", nil)
      }
    } catch {
      return (error.reason, nil)
    }
  }
}

struct ModelRequestVectorVerifier: Codable {
  var fleetID: UUID
  /// The gateway's roster id: the audience every request must name.
  var gatewayID: String
  /// The session's peer for a step that names none.
  var peer: String
  var now: Int64
  var maximumLifetime: Int64
  var maximumStartBytes: Int
  var maximumCost: Int64
  var consoleOnlyPermissions: [String]
  var genesisAnchor: VectorAnchor
  /// Names of roster objects, accepted in order against the genesis anchor; the last is current.
  var rosters: [String]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case gatewayID = "gateway_id"
    case peer, now
    case maximumLifetime = "maximum_lifetime"
    case maximumStartBytes = "maximum_start_bytes"
    case maximumCost = "maximum_cost"
    case consoleOnlyPermissions = "console_only_permissions"
    case genesisAnchor = "genesis_anchor"
    case rosters
  }
}

/// Collects each distinct start body once, under the name it is first used with; an accepted step carries the content
/// hash of the object in it.
private final class StartObjects {
  private(set) var byName: [String: String] = [:]
  private var names: [Data: String] = [:]

  func step(
    _ name: String, _ start: Data, _ expect: String, peer: String? = nil, reservation: UInt64? = nil
  ) throws -> VectorStep {
    let stored: String
    if let existing = names[start] {
      stored = existing
    } else {
      guard byName[name] == nil else { throw VectorError(description: "object name \(name) used twice") }
      byName[name] = start.base64EncodedString()
      names[start] = name
      stored = name
    }
    let contentHash =
      expect == "accepted"
      ? try SignedObject(parsing: ModelStart(parsing: start).object).contentHash.hex : nil
    return VectorStep(
      object: stored, expect: expect, contentHash: contentHash, peer: peer, reservation: reservation)
  }
}

// MARK: - Generator

/// `object` with its body's `"max_cost":50000` changed to `50001`, and nothing else: its signatures still cover its
/// header and its unchanged body digest.
private func alteredMaxCost(_ object: Data) throws -> Data {
  let from = Data(#""max_cost":50000"#.utf8)
  guard let range = object.range(of: from) else { throw VectorError(description: "max_cost 50000 not found") }
  var altered = object
  altered.replaceSubrange(range, with: Data(#""max_cost":50001"#.utf8))
  return altered
}

/// Builds the model request vectors with throwaway keys; only public keys are written out.
struct ModelRequestVectorGenerator {
  static let gateway = "gateway-1"
  static let provider = Data(
    #"{"model":"example-model","max_tokens":256,"messages":[{"role":"user","content":"Hello"}]}"#.utf8)
  static let otherProvider = Data(
    #"{"model":"example-model","max_tokens":256,"messages":[{"role":"user","content":"Goodbye"}]}"#.utf8)

  let fleet: RosterFixture
  let phone: SoftwareCompositeSigningKey
  let tablet: SoftwareCompositeSigningKey
  let watch: SoftwareCompositeSigningKey
  let gatewayKey: SoftwareCompositeSigningKey
  let stranger: SoftwareCompositeSigningKey
  let now = Fixture.now

  init() throws {
    fleet = try RosterFixture(keys: .fresh)
    phone = try SoftwareCompositeSigningKey()
    tablet = try SoftwareCompositeSigningKey()
    watch = try SoftwareCompositeSigningKey()
    gatewayKey = try SoftwareCompositeSigningKey()
    stranger = try SoftwareCompositeSigningKey()
  }

  /// The fixture's genesis with the built-in gateway role and gateway-1, an active phone, a suspended tablet and a
  /// watch that expired 30 seconds before now.
  func roster() throws -> RosterDocument {
    var roster = try fleet.genesis()
    roster.roles.append(
      RosterRole(
        name: "model-gateway", builtin: true,
        grants: ["node.model.serve", "node.heartbeat", "roster.read"].map {
          Grant(permission: $0, scope: GrantScope(), condition: .none)
        }))
    var gateway = roster.identities[2]
    gateway.id = Self.gateway
    gateway.identityKey.publicKey = gatewayKey.publicKey.rawRepresentation
    gateway.bindings = [RoleBinding(role: "model-gateway", scope: nil, expires: nil)]
    let hardware = KeyProtection(mldsa: .hardware, ecdsa: .hardware)
    func device(_ id: String, _ key: SoftwareCompositeSigningKey, status: IdentityStatus, expires: Int64?)
      -> RosterIdentity
    {
      RosterIdentity(
        id: id, kind: .clientDevice, owner: "operator",
        identityKey: RosterPublicKey(publicKey: key.publicKey.rawRepresentation, protection: hardware),
        presenceKey: nil, deviceClass: "phone", labels: [], bindings: [], status: status, expires: expires)
    }
    roster.identities += [
      gateway, device("phone", phone, status: .active, expires: nil),
      device("tablet", tablet, status: .suspended, expires: nil),
      device("watch", watch, status: .active, expires: now - 30),
    ]
    return roster
  }

  /// A request object, by the laptop unless `signers` says otherwise, whose body binds `provider` sent with `salt`
  /// unless `body` replaces it.
  private func object(
    salt: Data, provider: Data = Self.provider, signers: [ObjectSigner]? = nil,
    route: String = "example-route",
    maxCost: String = "50000", body: String? = nil, issuedAt: Int64? = nil, lifetime: Int64 = 120,
    audience: String = Self.gateway, fleetID: UUID = Fixture.fleet, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1,
    type: ObjectType = .modelRequest, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> SignedObject {
    let signers = signers ?? [.identity(.rosterKey("laptop"), fleet.operatorKey)]
    let issued = issuedAt ?? now
    let header = SignedObjectHeader(
      protocolVersion: .current, suite: .compositeMLDSA65ECDSAP256, objectType: type, fleetID: fleetID,
      uniqueID: uniqueID, issuedAt: issued, expiresAt: issued + lifetime, epoch: epoch,
      rosterVersion: rosterVersion,
      signer: signers[0].reference, presenceSigner: signers.dropFirst().first?.reference, audience: audience)
    let digest = requestDigest(salt: salt, body: provider).base64EncodedString()
    let text = body ?? #"{"route":"\#(route)","body_digest":"\#(digest)","max_cost":\#(maxCost)}"#
    return try SignedObject.sign(header: header, body: Data(text.utf8), signers: signers)
  }

  func file() throws -> ModelRequestVectorFile {
    let starts = StartObjects()
    let genesis = try roster()
    let rosterObject = try fleet.signedByVaultAndConsole(genesis, rosterVersion: 0)
    var objects = ["roster-1": rosterObject.base64EncodedString()]
    let salt = randomBytes(count: 32)
    func start(_ object: SignedObject, salt startSalt: Data = salt, provider: Data = Self.provider) -> Data {
      startBody(object: object.encoded, salt: startSalt, body: provider)
    }
    func bound(
      provider: Data = Self.provider, signers: [ObjectSigner]? = nil, route: String = "example-route",
      maxCost: String = "50000", issuedAt: Int64? = nil, lifetime: Int64 = 120,
      audience: String = Self.gateway,
      fleetID: UUID = Fixture.fleet, epoch: UInt64 = 1, rosterVersion: UInt64 = 1,
      type: ObjectType = .modelRequest,
      uniqueID: UUID = SignedObjectHeader.newUniqueID()
    ) throws -> Data {
      let salt = randomBytes(count: 32)
      return start(
        try object(
          salt: salt, provider: provider, signers: signers, route: route, maxCost: maxCost,
          issuedAt: issuedAt,
          lifetime: lifetime, audience: audience, fleetID: fleetID, epoch: epoch,
          rosterVersion: rosterVersion,
          type: type, uniqueID: uniqueID), salt: salt, provider: provider)
    }
    func withBody(_ text: (String) -> String) throws -> Data {
      let digest = requestDigest(salt: salt, body: Self.provider).base64EncodedString()
      return start(try object(salt: salt, body: text(digest)))
    }
    func single(
      _ name: String, _ description: String, _ start: Data, _ expect: String, peer: String? = nil
    ) throws -> VectorCase {
      VectorCase(
        name: name, description: description, steps: [try starts.step(name, start, expect, peer: peer)])
    }
    let byLaptop = try object(salt: salt)
    let valid = start(byLaptop)
    let slot = byLaptop.signatures[0]
    let mirrored = startBody(
      object: reframe(
        byLaptop,
        signatures: [
          SignatureSlot(
            signer: slot.signer, role: slot.role,
            signature: mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))
        ]), salt: salt, body: Self.provider)
    let otherSalt = randomBytes(count: 32)
    let shortDigest = Data(requestDigest(salt: salt, body: Self.provider).dropLast()).base64EncodedString()
    let longDigest = (requestDigest(salt: salt, body: Self.provider) + Data([0])).base64EncodedString()
    // The digest under a salt drawn until its standard base64 holds `+` or `/`, in the URL-safe alphabet.
    var urlSafeSalt = randomBytes(count: 32)
    while !requestDigest(salt: urlSafeSalt, body: Self.provider).base64EncodedString().contains(where: {
      $0 == "+" || $0 == "/"
    }) { urlSafeSalt = randomBytes(count: 32) }
    let urlSafeDigest = requestDigest(salt: urlSafeSalt, body: Self.provider).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    // The last character before the padding carries 2 unused bits; setting one keeps the decoded bytes for a lenient
    // decoder.
    let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    var paddingBits = Array(requestDigest(salt: salt, body: Self.provider).base64EncodedString().utf8)
    guard let value = alphabet.firstIndex(of: paddingBits[paddingBits.count - 2]) else {
      throw VectorError(description: "a digest's base64 outside the alphabet")
    }
    paddingBits[paddingBits.count - 2] = alphabet[value ^ 1]
    let paddingBitsDigest = String(decoding: paddingBits, as: UTF8.self)
    func withDigest(_ digest: String, salt digestSalt: Data = salt) throws -> Data {
      start(
        try object(
          salt: digestSalt, body: #"{"route":"example-route","body_digest":"\#(digest)","max_cost":50000}"#),
        salt: digestSalt)
    }
    // The provider request is padded for an object as long as the laptop's other one; an ECDSA signature's DER
    // takes 70 to 72 bytes, so it is signed again until it is.
    let padding =
      ModelRequestObject.maximumStartSize + 1 - 4 - byLaptop.encoded.count - 32 - Self.provider.count
    var oversized = Data()
    while oversized.count != ModelRequestObject.maximumStartSize + 1 {
      oversized = try bound(provider: Self.provider + Data(repeating: 0x20, count: padding))
    }
    let laptop = "laptop"
    let ownSalt = try resigned(byLaptop, body: byLaptop.body, salt: salt, by: fleet.operatorKey)
    let zeroSalt = Data(repeating: 0, count: 32)
    let oneByteSalt = Data(repeating: 0, count: 31) + Data([1])
    let ownZeroSalt = try resigned(byLaptop, body: byLaptop.body, salt: zeroSalt, by: fleet.operatorKey)
    let altered = try alteredMaxCost(byLaptop.encoded)
    func sized(_ size: Int) throws -> Data {
      try withBody { digest in
        let text = #"{"route":"example-route","body_digest":"\#(digest)","max_cost":50000"#
        return text + String(repeating: " ", count: size - text.utf8.count - 1) + "}"
      }
    }
    func maxCostZero(_ name: String, _ text: String) throws -> VectorCase {
      let zero = try bound(maxCost: text)
      return VectorCase(
        name: name,
        description:
          "max_cost \(text): a reservation of 1 is refused and records nothing, so one of 0 is then accepted.",
        steps: [
          try starts.step(name, zero, "max_cost_exceeded", reservation: 1),
          try starts.step(name, zero, "accepted", reservation: 0),
        ])
    }
    let laptopWithPresence: [ObjectSigner] = [
      .identity(.rosterKey(laptop), fleet.operatorKey), .presence(.rosterKey(laptop), fleet.operatorPresence),
    ]

    let cases = [
      try single(
        "accepted", "By the laptop, in its own session, bound to the provider request it carries.", valid,
        "accepted"),
      try single(
        "wrong-digest", "The laptop's request with another provider request, under the same salt.",
        start(byLaptop, provider: Self.otherProvider), "request_digest_mismatch"),
      try single(
        "wrong-audience", "Audience coordinator rather than the gateway's id.",
        try bound(audience: "coordinator"),
        "wrong_audience"),
      try single(
        "signer-not-peer", "The laptop's request, in the phone's session.", valid, "signer_not_peer",
        peer: "phone"),
      try single(
        "expired", "Issued 241 seconds ago for 120 seconds: past its expiry and the clock tolerance.",
        try bound(issuedAt: now - 241), "expired"),
      VectorCase(
        name: "repeat-with-another-body",
        description:
          "The laptop's request, then the same object with another salt and provider request, then the first copy "
          + "again: the second is refused for its digest before it could be a repeat, and changes nothing.",
        steps: [
          try starts.step("accepted", valid, "accepted"),
          try starts.step(
            "another-body", start(byLaptop, salt: otherSalt, provider: Self.otherProvider),
            "request_digest_mismatch"),
          try starts.step("accepted", valid, "repeat"),
        ]),
      VectorCase(
        name: "reservation-over-max-cost",
        description:
          "max_cost 50000, with a reservation of 50001: refused, recording nothing, so the same start with a "
          + "reservation of 50000 is new and accepted.",
        steps: [
          try starts.step("accepted", valid, "max_cost_exceeded", reservation: 50_001),
          try starts.step("accepted", valid, "accepted", reservation: 50_000),
        ]),
      try single(
        "short-salt", "The laptop's object followed by 31 bytes of salt.",
        startBody(object: byLaptop.encoded, salt: salt.dropLast(), body: Data()), "malformed_body"),
      try single(
        "length-past-end", "The object's length one byte more than the rest of the start body.",
        withUnsafeBytes(of: UInt32(valid.count - 4 + 1).bigEndian) { Data($0) } + valid.dropFirst(4),
        "malformed_body"),
      try single(
        "trailing-bytes", "A valid start body with one byte more: the byte joins the provider request.",
        valid + Data([0x20]), "request_digest_mismatch"),
      try single(
        "trailing-bytes-in-object", "The object's long holding one byte more than the object.",
        startBody(object: byLaptop.encoded + Data([0]), salt: salt, body: Self.provider), "malformed"),
      try single(
        "over-frame-limit",
        "4194305 bytes: a provider request padded with spaces, bound by the object's digest, one byte over a "
          + "frame's plaintext.", oversized, "body_too_large"),
      try single(
        "unknown-member", "A note member beside the three.",
        try withBody { #"{"route":"example-route","body_digest":"\#($0)","max_cost":50000,"note":"x"}"# },
        "unknown_field"),
      try single(
        "null-member", "route null.",
        try withBody { #"{"route":null,"body_digest":"\#($0)","max_cost":50000}"# }, "malformed_body"),
      try single(
        "duplicate-member-name", "route twice.",
        try withBody { #"{"route":"a","route":"b","body_digest":"\#($0)","max_cost":50000}"# },
        "duplicate_member_name"),
      try single(
        "non-ascii-member-name", "A member name, after escapes, outside ASCII.",
        try withBody { #"{"route":"a","body_digest":"\#($0)","max_cost":50000,"\u00e9":1}"# },
        "non_ascii_member_name"),
      try single(
        "max-cost-fraction", "max_cost 1.5.", try bound(maxCost: "1.5"), "non_integer_number"),
      try single(
        "max-cost-string", #"max_cost "50000", a string."#, try bound(maxCost: #""50000""#), "malformed_body"),
      try single("max-cost-negative", "max_cost -1.", try bound(maxCost: "-1"), "invalid_body"),
      try single(
        "max-cost-over-range", "max_cost 2^53, one more than the largest I-JSON integer.",
        try bound(maxCost: "9007199254740992"), "invalid_body"),
      try single(
        "max-cost-at-range", "max_cost 2^53 - 1.", try bound(maxCost: "9007199254740991"), "accepted"),
      try single(
        "max-cost-2-63", "max_cost 2^63, which no 64-bit integer holds.",
        try bound(maxCost: "9223372036854775808"), "malformed_body"),
      try maxCostZero("max-cost-zero", "0"),
      try maxCostZero("max-cost-negative-zero", "-0"),
      try single(
        "max-cost-altered",
        "The laptop's object with max_cost changed from 50000 to 50001 after signing: the signatures still verify, "
          + "but the body no longer matches the object's own digest.",
        startBody(object: altered, salt: salt, body: Self.provider), "body_digest_mismatch"),
      try single(
        "body-1-kib", "The object's body padded with spaces to exactly 1024 bytes.", try sized(1_024),
        "accepted"),
      try single(
        "body-over-1-kib", "The object's body padded with spaces to 1025 bytes.", try sized(1_025),
        "body_too_large"),
      try single(
        "salt-reused",
        "Bound to the provider request under the object's own body section salt, which the journal keeps.",
        startBody(object: ownSalt, salt: salt, body: Self.provider), "invalid_body"),
      try single(
        "salt-all-zero", "Bound to the provider request under a salt of 32 zero bytes, which anyone knows.",
        start(try object(salt: zeroSalt), salt: zeroSalt), "invalid_body"),
      try single(
        "salt-all-zero-expired",
        "Under a salt of 32 zero bytes, issued 241 seconds ago: the salt is checked before freshness.",
        start(try object(salt: zeroSalt, issuedAt: now - 241), salt: zeroSalt), "invalid_body"),
      try single(
        "salt-all-zero-with-another-body",
        "Under a salt of 32 zero bytes, with another provider request: the digest is first.",
        start(try object(salt: zeroSalt), salt: zeroSalt, provider: Self.otherProvider),
        "request_digest_mismatch"),
      try single(
        "salt-one-nonzero-byte", "Under a salt of 31 zero bytes and a last byte of 1.",
        start(try object(salt: oneByteSalt), salt: oneByteSalt), "accepted"),
      try single(
        "object-salt-all-zero",
        "The laptop's object signed again under an all-zero body section salt, with its start body's own salt: "
          + "the all-zero rule is the start body's salt's.",
        startBody(object: ownZeroSalt, salt: salt, body: Self.provider), "accepted"),
      try single(
        "route-with-star", "route example-*, which would read as a pattern.", try bound(route: "example-*"),
        "invalid_body"),
      try single(
        "route-not-token", "route with a space.", try bound(route: "example route"), "invalid_body"),
      try single(
        "digest-31-bytes", "body_digest of 31 bytes.",
        try withBody { _ in #"{"route":"example-route","body_digest":"\#(shortDigest)","max_cost":50000}"# },
        "invalid_body"),
      try single(
        "digest-33-bytes", "body_digest of 33 bytes: the digest, then a zero byte.",
        try withDigest(longDigest),
        "invalid_body"),
      try single(
        "digest-url-safe", "The right digest in the URL-safe base64 alphabet, with - and _ for + and /.",
        try withDigest(urlSafeDigest, salt: urlSafeSalt), "invalid_body"),
      try single(
        "digest-padding-bits",
        "The right digest with one of the 2 unused bits before its padding set, which a lenient decoder reads as "
          + "the same 32 bytes.", try withDigest(paddingBitsDigest), "invalid_body"),
      try single(
        "lifetime-120", "Expires 120 seconds after it was issued.", try bound(lifetime: 120), "accepted"),
      try single(
        "lifetime-121", "Expires 121 seconds after it was issued.", try bound(lifetime: 121),
        "lifetime_too_long"),
      try single(
        "presence-signed", "By the laptop's identity key and its presence key.",
        try bound(signers: laptopWithPresence), "accepted"),
      VectorCase(
        name: "exact-repeat",
        description:
          "The same start body three times: the second and third are repeats, never started again.",
        steps: [
          try starts.step("accepted", valid, "accepted"), try starts.step("accepted", valid, "repeat"),
          try starts.step("accepted", valid, "repeat"),
        ]),
      VectorCase(
        name: "mirrored-repeat",
        description:
          "The start body, then with its object's ECDSA half mirrored: a repeat, since signature bytes "
          + "are never compared.",
        steps: [
          try starts.step("accepted", valid, "accepted"), try starts.step("mirrored", mirrored, "repeat"),
        ]),
      VectorCase(
        name: "repeat-from-another-peer",
        description: "The laptop's start body, then again in the phone's session: refused, never answered.",
        steps: [
          try starts.step("accepted", valid, "accepted"),
          try starts.step("accepted", valid, "signer_not_peer", peer: "phone"),
        ]),
      VectorCase(
        name: "same-unique-id-other-request",
        description:
          "The laptop's request, then another it signed with the same unique id and max_cost 1: no exact repeat.",
        steps: [
          try starts.step("accepted", valid, "accepted"),
          try starts.step(
            "same-unique-id", try bound(maxCost: "1", uniqueID: byLaptop.header.uniqueID), "replayed"),
        ]),
      try single(
        "wrong-digest-and-audience",
        "Audience coordinator, with another provider request: the digest is first.",
        start(try object(salt: salt, audience: "coordinator"), provider: Self.otherProvider),
        "request_digest_mismatch"),
      try single(
        "expired-with-another-body", "Expired, with another provider request: the digest is first.",
        start(try object(salt: salt, issuedAt: now - 241), provider: Self.otherProvider),
        "request_digest_mismatch"),
      try single(
        "forged-with-another-body",
        "Under the laptop's label by a key the roster does not hold, with another provider request: the signature "
          + "is first.",
        start(
          try object(salt: salt, signers: [.identity(.rosterKey(laptop), stranger)]),
          provider: Self.otherProvider),
        "invalid_signature"),
      try single(
        "wrong-type", "A session-hello object type with a model request body.",
        try bound(type: .sessionHello),
        "unexpected_object_type"),
      try single(
        "presence-by-another", "By the laptop, with the console's presence signature.",
        try bound(
          signers: [
            .identity(.rosterKey(laptop), fleet.operatorKey),
            .presence(.rosterKey("console-1"), fleet.consolePresence),
          ]), "presence_signer_mismatch"),
      try single(
        "development-key", "By the development key, which a roster never resolves.",
        try bound(signers: [.identity(.developmentKey, fleet.developmentKey)]),
        "development_signer_not_accepted"),
      try single(
        "unknown-signer", "By an identity the roster does not list, in its own session.",
        try bound(signers: [.identity(.rosterKey("ghost"), stranger)]), "unknown_signer", peer: "ghost"),
      try single("wrong-fleet", "Another fleet's id.", try bound(fleetID: Fixture.otherFleet), "wrong_fleet"),
      try single("stale-epoch", "Epoch 0, below the highest seen.", try bound(epoch: 0), "stale_epoch"),
      try single(
        "not-yet-valid", "Issued 121 seconds from now.", try bound(issuedAt: now + 121), "not_yet_valid"),
      try single(
        "newer-roster", "Names roster version 2, which the gateway does not hold.",
        try bound(rosterVersion: 2),
        "roster_stale"),
      try single(
        "suspended-signer", "By the tablet, which is suspended, in its own session.",
        try bound(signers: [.identity(.rosterKey("tablet"), tablet)]), "signer_not_active", peer: "tablet"),
      try single(
        "expired-signer", "By the watch, which expired 30 seconds ago, in its own session.",
        try bound(signers: [.identity(.rosterKey("watch"), watch)]), "signer_expired", peer: "watch"),
    ]
    objects.merge(starts.byName) { $1 }
    return ModelRequestVectorFile(
      description: [
        "Model request vectors (docs/spec/gateway.md). The rosters in the verifier block are accepted in order",
        "against its genesis anchor at now; the last is current, and its epoch is the highest seen. Each case",
        "runs at now with a fresh replay store and an empty journal. Each step names a base64 start body in",
        "objects and is checked by a gateway whose roster id is gateway_id, in a session whose peer is the",
        "step's peer, or the verifier block's when absent. A new request is committed with the step's",
        "reservation in millionths of a USD, or 0 when absent, then journaled under its signer and unique id",
        "with its object's content hash: accepted, with that content_hash. A request the replay store holds",
        "is \"repeat\" when the journal holds it with the same content hash, and replayed otherwise. Anything",
        "else is the reason it is refused for. Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: ModelRequestVectorVerifier(
        fleetID: Fixture.fleet, gatewayID: Self.gateway, peer: laptop, now: now,
        maximumLifetime: ModelRequestObject.maximumLifetime,
        maximumStartBytes: ModelRequestObject.maximumStartSize,
        maximumCost: ModelRequestObject.maximumCost,
        consoleOnlyPermissions: RosterFixture.consoleOnly.sorted(),
        genesisAnchor: VectorAnchor(
          vaultNode: "vault-1",
          vaultNodeKey: fleet.vaultNode.publicKey.rawRepresentation.base64EncodedString(),
          console: "console-1",
          consolePresenceKey: fleet.consolePresence.publicKey.rawRepresentation.base64EncodedString()),
        rosters: ["roster-1"]),
      objects: objects, cases: cases)
  }
}

import CerebryteProtocol
import CerebryteStorage
import Foundation
import Testing

// Vectors live in spec/vectors/ for other implementations. Signing is hedged, so they are checked by
// verifying, never by re-signing. Regenerate both files with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write
// A file whose cases are unchanged and still verify is left as it is.

@Test(.timeLimit(.minutes(1))) func signedObjectVectorsVerifyAsSpecified() throws {
  #expect(try VectorFile.load().mismatches() == [])
}

// The persistent store must give the same results as the in-memory one, replay cases included.
@Test(.timeLimit(.minutes(1))) func signedObjectVectorsVerifyAsSpecifiedWithTheSQLiteReplayStore() throws {
  #expect(try VectorFile.load().mismatches(replayStore: makeSQLiteReplayStore) == [])
}

func makeSQLiteReplayStore() throws -> any ReplayStore {
  let connection = try Connection.openInMemory()
  try Migrator.apply(Migrator.pending(SQLiteReplayStore.migrations, in: connection), to: connection, at: 0)
  return SQLiteReplayStore(database: Database(connection))
}

// Every reason a vector can exercise has one. Unreachable through vectors: a suite floor above the only suite,
// a failing replay store, and two API misuses, not object properties: committing through another verifier,
// and a repeat check of an object never recorded.
@Test(.timeLimit(.minutes(1))) func signedObjectVectorsCoverEveryReachableRejection() throws {
  let expected = Set(try VectorFile.load().cases.flatMap { $0.steps.map(\.expect) })
  let unreachable: Set<SignedObjectRejection> = [
    .suiteBelowFloor, .replayStoreUnavailable, .checkedByAnotherVerifier, .notRecorded,
  ]
  for reason in SignedObjectRejection.allCases where !unreachable.contains(reason) {
    #expect(expected.contains(reason.rawValue), "no vector for \(reason.rawValue)")
  }
}

@Test(
  .timeLimit(.minutes(1)), .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeSignedObjectVectors() throws {
  try writeVectors(try VectorGenerator().file(), to: VectorFile.url)
}

// MARK: - File format

func vectorURL(_ name: String) -> URL {
  URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/\(name)")
}

struct VectorError: Error, CustomStringConvertible {
  let description: String
}

/// A vector file: verifier settings, each distinct object once (base64, by name), and cases whose steps name
/// the objects.
protocol VectorDocument: Codable {
  var objects: [String: String] { get set }
  var cases: [VectorCase] { get set }
  /// The same file with every public key blanked.
  func withoutKeys() -> Self
  /// One line per step whose result or content hash differs from the file; empty when all match.
  func mismatches() throws -> [String]
}

extension VectorDocument {
  static func load(from url: URL) throws -> Self {
    try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
  }

  func object(_ name: String) throws -> Data {
    guard let object = objects[name].flatMap({ Data(base64Encoded: $0) }) else {
      throw VectorError(description: "no object named \(name)")
    }
    return object
  }

  /// Settings and cases only, without keys, objects or hashes: what changes when the cases do.
  var manifest: Self {
    var copy = withoutKeys()
    copy.objects = [:]
    for caseIndex in copy.cases.indices {
      for stepIndex in copy.cases[caseIndex].steps.indices {
        copy.cases[caseIndex].steps[stepIndex].contentHash = nil
      }
    }
    return copy
  }
}

/// Writes `generated` unless the file already has the same cases and settings and still verifies: signing is
/// randomized, so rewriting would change every object without changing what the vectors test.
func writeVectors<File: VectorDocument>(_ generated: File, to url: URL) throws {
  try write(kept(try? File.load(from: url), else: generated), to: url)
}

/// `existing` while it has the same cases and settings as `generated` and still verifies; otherwise `generated`.
func kept<File: VectorDocument>(_ existing: File?, else generated: File) throws -> File {
  if let existing, try vectorEncoder.encode(existing.manifest) == vectorEncoder.encode(generated.manifest),
    try existing.mismatches().isEmpty
  {
    return existing
  }
  return generated
}

func write<File: VectorDocument>(_ file: File, to url: URL) throws {
  try encodedVector(file).write(to: url)
}

/// The bytes ``write(_:to:)`` writes.
func encodedVector<File: Encodable>(_ file: File) throws -> Data {
  try vectorEncoder.encode(file) + Data("\n".utf8)
}

private let vectorEncoder: JSONEncoder = {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
  return encoder
}()

func publicKey(base64 value: String) throws -> CompositePublicKey {
  guard let raw = Data(base64Encoded: value) else { throw VectorError(description: "key is not base64") }
  return try CompositePublicKey(rawRepresentation: raw)
}

struct VectorFile: VectorDocument {
  static let url = vectorURL("signed-object.json")

  var description: String
  var verifier: VectorVerifier
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> VectorFile { try load(from: url) }

  func withoutKeys() -> VectorFile {
    var copy = self
    for index in copy.verifier.signers.indices {
      copy.verifier.signers[index].identityKey = ""
      copy.verifier.signers[index].presenceKey = copy.verifier.signers[index].presenceKey.map { _ in "" }
    }
    return copy
  }

  func mismatches() throws -> [String] { try mismatches(replayStore: { InMemoryReplayStore() }) }

  /// - Parameter replayStore: makes a fresh, empty store for each case.
  func mismatches(replayStore: () throws -> any ReplayStore) throws -> [String] {
    let directory = try verifier.directory()
    let policy = VerifierPolicy(
      fleetID: verifier.fleetID, audiences: Set(verifier.audiences),
      minimumSuite: SignatureSuite(rawValue: verifier.minimumSuite),
      defaultMaximumLifetime: verifier.defaultMaximumLifetime)
    let type = try ObjectType(verifier.expectedObjectType)
    var found: [String] = []
    for vectorCase in cases {
      let objectVerifier = SignedObjectVerifier(
        policy: policy, clock: ManualClock(verifier.now), replayStore: try replayStore())
      for (index, step) in vectorCase.steps.enumerated() {
        let encoded = try object(step.object)
        var result = "accepted"
        var contentHash: String?
        do {
          contentHash = try objectVerifier.verify(
            encoded, expecting: type, signers: directory, highestEpochSeen: verifier.highestEpochSeen
          ).object.contentHash.hex
        } catch {
          result = error.rawValue
        }
        if result != step.expect || contentHash != step.contentHash {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result)")
        }
      }
    }
    return found
  }
}

struct VectorVerifier: Codable {
  var fleetID: UUID
  var audiences: [String]
  var minimumSuite: UInt16
  var expectedObjectType: String
  var defaultMaximumLifetime: Int64
  var now: Int64
  var highestEpochSeen: UInt64
  var rosterVersion: UInt64
  var signers: [VectorSigner]

  enum CodingKeys: String, CodingKey {
    case fleetID = "fleet_id"
    case audiences
    case minimumSuite = "minimum_suite"
    case expectedObjectType = "expected_object_type"
    case defaultMaximumLifetime = "maximum_lifetime"
    case now
    case highestEpochSeen = "highest_epoch_seen"
    case rosterVersion = "roster_version"
    case signers
  }

  func directory() throws -> TestDirectory {
    var entries: [SignerReference: DirectoryEntry] = [:]
    for signer in signers {
      entries[.rosterKey(signer.id)] = DirectoryEntry(
        identityKey: try publicKey(base64: signer.identityKey),
        presenceKey: try signer.presenceKey.map { try publicKey(base64: $0) },
        isActive: signer.status == "active", expiresAt: signer.expires)
    }
    return TestDirectory(rosterVersion: rosterVersion, entries: entries)
  }
}

struct VectorSigner: Codable {
  var id: String
  var identityKey: String
  var presenceKey: String?
  var status: String
  var expires: Int64?

  enum CodingKeys: String, CodingKey {
    case id
    case identityKey = "identity_public_key"
    case presenceKey = "presence_public_key"
    case status, expires
  }
}

struct VectorCase: Codable {
  var name: String
  var description: String
  var steps: [VectorStep]
  /// Roster vectors only: the anchor this case is verified against, in place of the file's.
  var genesisAnchor: VectorAnchor? = nil
  /// Roster vectors only: the engine version this case is verified as. A case without one holds under any engine
  /// version from 0.1.1 up.
  var engineVersion: String? = nil
  /// Roster and roster chain vectors: "development" for a case verified under a development key, the chain file's
  /// or, in the roster vectors, the case's own.
  var trust: String? = nil
  /// Roster vectors only: the development key a case with trust "development" is verified under.
  var developmentKey: String? = nil
  /// Checkpoint vectors only: issued-at of the checkpoint a node holds after the steps.
  var heldIssuedAt: Int64? = nil
  /// Sealed-box vectors only: who opens the case's boxes, and how.
  var opening: VectorOpening? = nil
  /// Relay admission vectors only: the roster the case runs against, in place of the last of its trust's chain.
  var roster: String? = nil
  /// Relay admission vectors only: the object whose record is held after the steps.
  var held: String? = nil

  enum CodingKeys: String, CodingKey {
    case name, description, steps
    case genesisAnchor = "genesis_anchor"
    case engineVersion = "engine_version"
    case trust
    case developmentKey = "development_public_key"
    case heldIssuedAt = "held_issued_at"
    case opening, roster, held
  }
}

struct VectorStep: Codable {
  /// The name of an entry in the file's objects.
  var object: String
  /// "accepted" or a rejection reason.
  var expect: String
  /// Hex SHA-256 over protected header and body digest, for accepted steps.
  var contentHash: String?
  /// Roster chain vectors only: the verifier's clock for this step, Unix seconds.
  var now: Int64? = nil
  /// Sealed-box vectors only: what an `opened` step yields, base64.
  var plaintext: String? = nil
  /// Roster vectors only: the versions an `engine_too_old` step's refusal names.
  var detail: VectorEngineDetail? = nil
  /// Relay admission vectors only: for a refused step, whether it raises an alert.
  var alert: Bool? = nil
  /// Model request vectors only: the session's peer, in place of the verifier block's.
  var peer: String? = nil
  /// Model request vectors only: the gateway's reservation for the start, in millionths of a USD, in place of 0.
  var reservation: UInt64? = nil
  /// Gateway sign-in vectors only: for an accepted step, the last second its signer serves, `null` for none.
  var servesUntil: VectorServesUntil? = nil

  enum CodingKeys: String, CodingKey {
    case object, expect
    case contentHash = "content_hash"
    case now, plaintext, detail, alert, peer, reservation
    case servesUntil = "serves_until"
  }
}

struct VectorEngineDetail: Codable, Equatable {
  var minimumEngineVersion: String
  var engineVersion: String

  enum CodingKeys: String, CodingKey {
    case minimumEngineVersion = "minimum_engine_version"
    case engineVersion = "engine_version"
  }
}

/// Collects each distinct object once, under the name it is first used with.
final class VectorObjects {
  private(set) var byName: [String: String] = [:]
  private var names: [Data: String] = [:]

  func step(
    _ name: String, _ object: Data, _ expect: String, now: Int64? = nil, alert: Bool? = nil
  ) throws -> VectorStep {
    let stored: String
    if let existing = names[object] {
      stored = existing
    } else {
      guard byName[name] == nil else { throw VectorError(description: "object name \(name) used twice") }
      byName[name] = object.base64EncodedString()
      names[object] = name
      stored = name
    }
    let contentHash = expect == "accepted" ? try SignedObject(parsing: object).contentHash.hex : nil
    return VectorStep(object: stored, expect: expect, contentHash: contentHash, now: now, alert: alert)
  }
}

// MARK: - Generator

/// Builds the vector file with throwaway keys; only public keys are written out.
struct VectorGenerator {
  let alice: SoftwareCompositeSigningKey
  let alicePresence: SoftwareCompositeSigningKey
  let bob: SoftwareCompositeSigningKey
  let suspended: SoftwareCompositeSigningKey
  let expired: SoftwareCompositeSigningKey
  let now = Fixture.now

  init() throws {
    alice = try SoftwareCompositeSigningKey()
    alicePresence = try SoftwareCompositeSigningKey()
    bob = try SoftwareCompositeSigningKey()
    suspended = try SoftwareCompositeSigningKey()
    expired = try SoftwareCompositeSigningKey()
  }

  func file() throws -> VectorFile {
    let objects = VectorObjects()
    let cases = try cases(objects)
    return VectorFile(
      description: [
        "Signed-object test vectors (docs/spec/signed-object.md). Run each case against a fresh replay store,",
        "steps in order, with the verifier settings below. Each step names a base64 entry in objects. Signing",
        "is hedged, so check by verifying, never by re-signing. Keys are throwaway; only public keys are included.",
      ].joined(separator: " "),
      verifier: VectorVerifier(
        fleetID: Fixture.fleet, audiences: [Fixture.audience], minimumSuite: 1,
        expectedObjectType: Fixture.objectType, defaultMaximumLifetime: VerifierPolicy.defaultMaximumLifetime,
        now: now, highestEpochSeen: 1, rosterVersion: 1,
        signers: [
          signer("alice", alice, presence: alicePresence),
          signer("bob", bob),
          signer("sam", suspended, status: "suspended"),
          signer("eve", expired, expires: now - 1),
        ]),
      objects: objects.byName, cases: cases)
  }

  private func signer(
    _ id: String, _ key: SoftwareCompositeSigningKey, presence: SoftwareCompositeSigningKey? = nil,
    status: String = "active", expires: Int64? = nil
  ) -> VectorSigner {
    VectorSigner(
      id: id, identityKey: key.publicKey.rawRepresentation.base64EncodedString(),
      presenceKey: presence?.publicKey.rawRepresentation.base64EncodedString(), status: status,
      expires: expires)
  }

  private func cases(_ objects: VectorObjects) throws -> [VectorCase] {
    let valid = try sign()
    let slot = valid.signatures[0]
    let input = signatureInput(of: valid)
    let headerEnd = 4 + valid.encodedHeader.count
    let saltOffset = headerEnd + 32 + 4
    let slotStart = valid.encoded.count - slot.signature.count - 4 - 1 - 7
    let mirrored = reframe(
      valid,
      signatures: [slotWith(mldsaHalf(of: slot.signature) + (try mirrorS(of: ecdsaHalf(of: slot.signature))))]
    )
    let second = try alice.signature(for: input, context: context(for: Fixture.objectType))
    let recombined = reframe(
      valid, signatures: [slotWith(mldsaHalf(of: slot.signature) + ecdsaHalf(of: second))])
    let otherContext = try alice.signature(for: input, context: context(for: "lease-request"))
    let withPresence = try SignedObject.sign(
      header: try Fixture.header(presenceSigner: .rosterKey("alice")), body: Fixture.body,
      signers: [.identity(.rosterKey("alice"), alice), .presence(.rosterKey("alice"), alicePresence)])
    let identityList = Data([0x01]) + label(.rosterKey("alice"), .identity)
    let audience = Data(Fixture.audience.utf8)
    var shortBody = Data(valid.encoded.prefix(headerEnd + 32)) + Data([0, 0, 0, 31]) + valid.salt.prefix(31)
    shortBody += valid.encoded.suffix(from: valid.encoded.startIndex + slotStart - 1)
    var sameTimes = valid.encodedHeader
    let issuedAtOffset = 6 + 1 + Fixture.objectType.utf8.count + 32
    sameTimes.replaceSubrange(
      issuedAtOffset + 8..<issuedAtOffset + 16, with: sameTimes[issuedAtOffset..<issuedAtOffset + 8])

    let fromAnotherSigner = try SignedObject.sign(
      header: try Fixture.header(signer: .rosterKey("bob"), presenceSigner: .rosterKey("alice")),
      body: Fixture.body,
      signers: [.identity(.rosterKey("bob"), bob), .presence(.rosterKey("alice"), alicePresence)])

    let sharedHeader = try Fixture.header()
    let firstOfPair = try SignedObject.sign(
      header: sharedHeader, body: Fixture.body, signers: [.identity(.rosterKey("alice"), alice)])
    let secondOfPair = try SignedObject.sign(
      header: sharedHeader, body: Data(#"{"job":"deploy","class":"ci"}"#.utf8),
      signers: [.identity(.rosterKey("alice"), alice)])

    func single(_ name: String, _ description: String, _ object: Data, _ expect: String) throws -> VectorCase
    {
      VectorCase(name: name, description: description, steps: [try objects.step(name, object, expect)])
    }
    func withByte(_ value: UInt8, at offset: Int) -> Data {
      var copy = valid.encoded
      copy[copy.startIndex + offset] = value
      return copy
    }
    func withHeader(_ header: Data) -> Data { reframe(valid, header: header, signatures: valid.signatures) }

    return try [
      single("valid", "Identity signature only.", valid.encoded, "accepted"),
      single(
        "valid-with-presence",
        "Identity and presence signatures by the same signer, both listed in the header.",
        withPresence.encoded, "accepted"),
      single(
        "issued-at-at-tolerance", "Issued exactly 120 s in the verifier's future.",
        try sign(issuedAt: now + 120).encoded, "accepted"),
      single(
        "expiry-at-tolerance", "Expired exactly 120 s ago.",
        try sign(issuedAt: now - 3600, expiresAt: now - 120).encoded, "accepted"),
      single(
        "issued-at-beyond-tolerance", "Issued 121 s in the verifier's future.",
        try sign(issuedAt: now + 121).encoded, "not_yet_valid"),
      single(
        "expired-beyond-tolerance", "Expired 121 s ago.",
        try sign(issuedAt: now - 3600, expiresAt: now - 121).encoded, "expired"),
      single(
        "lifetime-at-maximum", "Expiry exactly 86400 s after issued-at.",
        try sign(issuedAt: now - 100, expiresAt: now - 100 + 86_400).encoded, "accepted"),
      single(
        "lifetime-over-maximum", "Expiry 86401 s after issued-at.",
        try sign(issuedAt: now - 100, expiresAt: now - 100 + 86_401).encoded, "lifetime_too_long"),
      single(
        "bad-mldsa-half", "First byte of the ML-DSA-65 half flipped.",
        reframe(valid, signatures: [slotWith(flipping(slot.signature, at: 0))]), "invalid_signature"),
      single(
        "bad-ecdsa-half", "Last byte of the DER ECDSA half flipped (DER stays well formed).",
        reframe(valid, signatures: [slotWith(flipping(slot.signature, at: slot.signature.count - 1))]),
        "invalid_signature"),
      single(
        "wrong-context", "Signed under the context of object type lease-request; the header says job-spec.",
        reframe(valid, signatures: [slotWith(otherContext)]), "invalid_signature"),
      single(
        "unexpected-object-type", "A valid lease-request object where a job-spec is expected.",
        try sign(type: "lease-request").encoded, "unexpected_object_type"),
      single(
        "tampered-header", "Last header byte (the audience) flipped.",
        flipping(valid.encoded, at: headerEnd - 1),
        "invalid_signature"),
      single(
        "tampered-body-digest", "First byte of the body digest flipped.",
        flipping(valid.encoded, at: headerEnd),
        "invalid_signature"),
      single(
        "tampered-body", "First body byte flipped.", flipping(valid.encoded, at: saltOffset + 32),
        "body_digest_mismatch"),
      single(
        "wrong-salt", "First salt byte flipped.", flipping(valid.encoded, at: saltOffset),
        "body_digest_mismatch"),
      single(
        "wrong-fleet", "Signed for another fleet.", try sign(fleet: Fixture.otherFleet).encoded, "wrong_fleet"
      ),
      single(
        "wrong-audience", "Addressed to worker-2.", try sign(audience: "worker-2").encoded, "wrong_audience"),
      single(
        "older-epoch", "Epoch 0; the verifier has seen epoch 1.", try sign(epoch: 0).encoded, "stale_epoch"),
      VectorCase(
        name: "replayed", description: "The same object twice.",
        steps: [
          objects.step("valid", valid.encoded, "accepted"), objects.step("valid", valid.encoded, "replayed"),
        ]),
      single(
        "mirrored-ecdsa-verifies", "ECDSA half replaced by its mirror (r, n - s): verifies on its own.",
        mirrored,
        "accepted"),
      VectorCase(
        name: "mirrored-ecdsa-replay",
        description: "The mirrored object after the original: same signer and unique id, so a replay.",
        steps: [
          objects.step("valid", valid.encoded, "accepted"), objects.step("mirrored", mirrored, "replayed"),
        ]),
      VectorCase(
        name: "recombined-halves-replay",
        description: "ML-DSA half of one signature with the ECDSA half of another over the same message.",
        steps: [
          objects.step("valid", valid.encoded, "accepted"),
          objects.step("recombined", recombined, "replayed"),
        ]),
      VectorCase(
        name: "same-unique-id-different-content",
        description: [
          "Two objects by alice with the same unique id and different bodies. Replay is keyed on (signer,",
          "unique id), never on content, so the second is a replay.",
        ].joined(separator: " "),
        steps: [
          objects.step("same-unique-id-first", firstOfPair.encoded, "accepted"),
          objects.step("same-unique-id-second", secondOfPair.encoded, "replayed"),
        ]),
      single("truncated", "Last byte removed.", valid.encoded.dropLast(), "malformed"),
      single("trailing-bytes", "One zero byte appended.", valid.encoded + [0x00], "malformed"),
      single(
        "header-trailing-bytes", "A zero byte appended inside the protected header.",
        withHeader(valid.encodedHeader + [0x00]), "malformed"),
      single(
        "body-section-short", "Body section of 31 bytes, shorter than the salt.", shortBody, "malformed"),
      single(
        "signature-count-zero", "No signature slots.", reframe(valid, signatures: []), "malformed"),
      single(
        "signature-count-three", "Three signature slots.",
        reframe(valid, signatures: [slot, slot, slot]), "malformed"),
      single(
        "unknown-signer-kind", "Signature slot signer kind 4.", withByte(0x04, at: slotStart), "malformed"),
      single("unknown-role", "Signature slot role 3.", withByte(0x03, at: slotStart + 7), "malformed"),
      single(
        "audience-with-bom", "Audience is a UTF-8 byte-order mark followed by worker-1.",
        withHeader(header(valid, signerList: identityList, audience: Data([0xEF, 0xBB, 0xBF]) + audience)),
        "malformed"),
      single(
        "audience-not-a-token", "Audience contains a space.",
        withHeader(header(valid, signerList: identityList, audience: Data("worker 1".utf8))), "malformed"),
      single("expiry-not-after-issued-at", "Expiry equal to issued-at.", withHeader(sameTimes), "malformed"),
      single(
        "header-list-without-identity", "The header's signer list holds only a presence label.",
        withHeader(
          header(valid, signerList: Data([0x01]) + label(.rosterKey("alice"), .presence), audience: audience)),
        "malformed"),
      single(
        "duplicate-slots", "The identity slot twice.", reframe(valid, signatures: [slot, slot]),
        "signer_list_mismatch"),
      single(
        "presence-slot-stripped", "The header lists a presence signature that the object no longer carries.",
        reframe(withPresence, signatures: [withPresence.signatures[0]]), "signer_list_mismatch"),
      single(
        "slot-relabeled", "The identity slot relabeled as signer sam.",
        reframe(
          valid,
          signatures: [SignatureSlot(signer: .rosterKey("sam"), role: .identity, signature: slot.signature)]),
        "signer_list_mismatch"),
      single(
        "presence-by-another-signer",
        "Bob's object with a presence signature by alice, listed in the header.",
        fromAnotherSigner.encoded, "presence_signer_mismatch"),
      single(
        "unknown-suite", "Suite 2 in the header.", try sign(suite: SignatureSuite(rawValue: 2)).encoded,
        "unknown_suite"),
      single(
        "version-below-floor", "Protocol version 0.9.",
        try sign(version: ProtocolVersion(major: 0, minor: 9)).encoded, "protocol_version_below_floor"),
      single(
        "version-unsupported", "Protocol version 1.1, newer than this verifier.",
        try sign(version: ProtocolVersion(major: 1, minor: 1)).encoded, "unsupported_protocol_version"),
      single(
        "unknown-signer", "Signer mallory is not in the roster.",
        try sign(signer: "mallory", key: try SoftwareCompositeSigningKey()).encoded, "unknown_signer"),
      single(
        "roster-stale", "Names roster version 2; the verifier holds version 1.",
        try sign(rosterVersion: 2).encoded,
        "roster_stale"),
      single(
        "suspended-signer", "Signer sam is suspended.", try sign(signer: "sam", key: suspended).encoded,
        "signer_not_active"),
      single(
        "expired-signer", "Signer eve expired a second ago.", try sign(signer: "eve", key: expired).encoded,
        "signer_expired"),
      single(
        "session-certificate-signer", "Session certificate signers are reserved.",
        try sign(reference: .sessionCertificate(Data(repeating: 0x5A, count: 32))).encoded,
        "unsupported_signer_reference"),
      single(
        "development-signer", "The development key, which a roster-backed verifier never resolves.",
        try sign(reference: .developmentKey).encoded, "development_signer_not_accepted"),
    ]
  }

  private func slotWith(_ signature: Data) -> SignatureSlot {
    SignatureSlot(signer: .rosterKey("alice"), role: .identity, signature: signature)
  }

  private func sign(
    signer: String = "alice", key: SoftwareCompositeSigningKey? = nil, reference: SignerReference? = nil,
    type: String = Fixture.objectType, version: ProtocolVersion = .current,
    suite: SignatureSuite = .compositeMLDSA65ECDSAP256, fleet: UUID = Fixture.fleet, issuedAt: Int64? = nil,
    expiresAt: Int64? = nil, epoch: UInt64 = 1, rosterVersion: UInt64 = 1, audience: String = Fixture.audience
  ) throws -> SignedObject {
    let issuedAt = issuedAt ?? now
    let header = try Fixture.header(
      signer: reference ?? .rosterKey(signer), type: type, version: version, suite: suite, fleet: fleet,
      issuedAt: issuedAt, expiresAt: expiresAt ?? issuedAt + 3600, epoch: epoch, rosterVersion: rosterVersion,
      audience: audience)
    return try SignedObject.sign(
      header: header, body: Fixture.body, signers: [.identity(header.signer, key ?? alice)])
  }
}

extension Data {
  var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// The engine version the tests verify a vector case as when it names none: fixed, so that the vectors do not
/// depend on the version of the engine checking them.
let unnamedVectorEngineVersion = "0.1.1"

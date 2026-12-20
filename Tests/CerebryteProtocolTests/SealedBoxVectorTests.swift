import Foundation
import Testing

@testable import CerebryteProtocol

// Sealed-box vectors (spec/vectors/sealed-box.json). The sender's randomness cannot be fixed, so boxes are checked
// by opening them with the prekey seeds in the file, never by sealing again. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sealedBoxVectorsOpenAsSpecified() throws {
  #expect(try SealedBoxVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sealedBoxVectorsCoverEveryRejection() throws {
  let file = try SealedBoxVectorFile.load()
  let expected = Set(file.cases.flatMap { $0.steps.map(\.expect) })
  for reason in SealedBoxRejection.allCases {
    #expect(expected.contains(reason.rawValue), "no vector for \(reason.rawValue)")
  }
  #expect(
    file.cases.contains { $0.steps.contains { Data(base64Encoded: $0.plaintext ?? "")?.count == 1021 } })
}

/// The binding's bytes are deterministic, so they are compared byte for byte.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func sealedBoxVectorBindingEncodingMatches() throws {
  let opener = try SealedBoxVectorFile.load().opener
  #expect(try opener.binding.binding().encoded?.hex == opener.bindingEncoding)
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded, .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeSealedBoxVectors() throws {
  try writeVectors(try SealedBoxVectorGenerator().file(), to: SealedBoxVectorFile.url)
}

// MARK: - File format

struct SealedBoxVectorFile: VectorDocument {
  static let url = vectorURL("sealed-box.json")

  var description: String
  var opener: SealedBoxVectorOpener
  var objects: [String: String]
  var cases: [VectorCase]

  static func load() throws -> SealedBoxVectorFile { try load(from: url) }

  func withoutKeys() -> SealedBoxVectorFile {
    var copy = self
    for index in copy.opener.prekeys.indices { copy.opener.prekeys[index].seed = "" }
    return copy
  }

  func mismatches() throws -> [String] {
    var keys: [String: (prekeyID: UUID, key: PrekeyPrivateKey)] = [:]
    for prekey in opener.prekeys {
      guard let seed = Data(base64Encoded: prekey.seed) else { throw VectorError(description: "seed") }
      keys[prekey.node] = (prekey.prekeyID, try PrekeyPrivateKey(seed: seed))
    }
    var found: [String] = []
    for vectorCase in cases {
      guard let opening = vectorCase.opening else {
        throw VectorError(description: "\(vectorCase.name): opening")
      }
      let binding = try (opening.binding ?? opener.binding).binding()
      let held = opening.holdsPrekey ?? true ? keys[opening.recipient] : nil
      for (index, step) in vectorCase.steps.enumerated() {
        let box = try object(step.object)
        var result = "opened"
        var plaintext: String?
        do {
          plaintext = try SealedBox(parsing: box).open(
            as: opening.recipient, binding: binding,
            minimumSuite: SignatureSuite(rawValue: opening.minimumSuite ?? opener.minimumSuite),
            privateKey: { $0 == held?.prekeyID ? held?.key : nil }
          ).base64EncodedString()
        } catch {
          result = error.rawValue
        }
        if result != step.expect || plaintext != step.plaintext {
          found.append("\(vectorCase.name) step \(index): expected \(step.expect), got \(result)")
        }
      }
    }
    return found
  }
}

struct SealedBoxVectorOpener: Codable {
  var minimumSuite: UInt16
  var binding: VectorBinding
  /// Hex of the default binding's encoding (docs/spec/sealed-box.md, "Binding").
  var bindingEncoding: String
  var prekeys: [VectorPrekey]

  enum CodingKeys: String, CodingKey {
    case minimumSuite = "minimum_suite"
    case binding
    case bindingEncoding = "binding_encoding"
    case prekeys
  }
}

/// A binding whose signer is a roster identity.
struct VectorBinding: Codable {
  var purpose: String
  var fleetID: UUID
  var signer: String
  var uniqueID: UUID

  enum CodingKeys: String, CodingKey {
    case purpose
    case fleetID = "fleet_id"
    case signer
    case uniqueID = "unique_id"
  }

  init(_ binding: SealBinding) throws {
    guard case .rosterKey(let id) = binding.signer else { throw VectorError(description: "signer") }
    purpose = binding.purpose.rawValue
    fleetID = binding.fleetID
    signer = id
    uniqueID = binding.uniqueID
  }

  func binding() throws -> SealBinding {
    guard let purpose = SealPurpose(rawValue: purpose) else { throw VectorError(description: "purpose") }
    return SealBinding(purpose: purpose, fleetID: fleetID, signer: .rosterKey(signer), uniqueID: uniqueID)
  }
}

/// A node's prekey: its id, and the 32-byte X-Wing seed of its private key.
struct VectorPrekey: Codable {
  var node: String
  var prekeyID: UUID
  var seed: String

  enum CodingKeys: String, CodingKey {
    case node
    case prekeyID = "prekey_id"
    case seed
  }
}

/// How a case's boxes are opened: by which recipient, and anything that differs from the opener block.
struct VectorOpening: Codable {
  var recipient: String
  var binding: VectorBinding?
  var minimumSuite: UInt16?
  /// False when the recipient no longer holds its prekey.
  var holdsPrekey: Bool?

  init(
    recipient: String, binding: VectorBinding? = nil, minimumSuite: UInt16? = nil, holdsPrekey: Bool? = nil
  ) {
    self.recipient = recipient
    self.binding = binding
    self.minimumSuite = minimumSuite
    self.holdsPrekey = holdsPrekey
  }

  enum CodingKeys: String, CodingKey {
    case recipient, binding
    case minimumSuite = "minimum_suite"
    case holdsPrekey = "holds_prekey"
  }
}

// MARK: - Generator

/// Builds the sealed-box vectors with throwaway prekeys, whose seeds are written out so the boxes can be opened.
struct SealedBoxVectorGenerator {
  static let nodeCount = 16
  var nodes: [(id: String, prekeyID: UUID, key: PrekeyPrivateKey)]
  let binding = SealBinding(
    purpose: .jobPayload, fleetID: Fixture.fleet, signer: .rosterKey("laptop"),
    uniqueID: UUID(uuid: (0x5E, 0xA1, 0xED, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 1)))

  init() throws {
    nodes = try (0..<Self.nodeCount).map { index in
      let byte = UInt8(index + 1)
      return (
        "node-\(String(format: "%02d", index))",
        UUID(
          uuid: (
            byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte
          )),
        try PrekeyPrivateKey()
      )
    }
    // Two more, whose ids sort one way as bytes and the other way as case-insensitive text.
    nodes += try ["node-Z", "node-a"].enumerated().map { index, id in
      let byte = UInt8(0x21 + index)
      return (
        id,
        UUID(
          uuid: (
            byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte, byte
          )),
        try PrekeyPrivateKey()
      )
    }
  }

  func file() throws -> SealedBoxVectorFile {
    let objects = VectorObjects()
    let cases = try cases(objects)
    return SealedBoxVectorFile(
      description: [
        "Sealed-box vectors (docs/spec/sealed-box.md). Open each step's box (a base64 entry in objects) as the",
        "case's recipient, under the opener block's binding and minimum suite unless the case's opening gives",
        "others, holding the recipient's prekey from the opener block unless holds_prekey is false. Expect",
        "opened with the base64 plaintext, or a rejection reason. The sender's randomness cannot be fixed, so",
        "check an implementation by opening these boxes and by sealing boxes these rules open, never by",
        "comparing sealed bytes. The binding's encoding is deterministic and is given in hex. Keys are",
        "throwaway; the prekey seeds are included so the boxes can be opened.",
      ].joined(separator: " "),
      opener: SealedBoxVectorOpener(
        minimumSuite: 1, binding: try VectorBinding(binding),
        bindingEncoding: try bindingEncoding(),
        prekeys: nodes.map {
          VectorPrekey(node: $0.id, prekeyID: $0.prekeyID, seed: $0.key.seed.base64EncodedString())
        }),
      objects: objects.byName, cases: cases)
  }

  private func bindingEncoding() throws -> String {
    guard let encoded = binding.encoded else { throw VectorError(description: "binding") }
    return encoded.hex
  }

  private func recipients(_ count: Int) -> [SealRecipient] {
    recipients(nodes.prefix(count))
  }

  private func recipients(_ nodes: ArraySlice<(id: String, prekeyID: UUID, key: PrekeyPrivateKey)>)
    -> [SealRecipient]
  {
    nodes.map {
      SealRecipient(id: $0.id, prekeyID: $0.prekeyID, publicKey: $0.key.xwing.publicKey)
    }
  }

  private func cases(_ objects: VectorObjects) throws -> [VectorCase] {
    let payload = Data(#"{"task":{"exit_code":0,"kind":"diagnostic","run_seconds":5}}"#.utf8)
    let single = try SealedBox.seal(payload, to: recipients(1), binding: binding)
    let pair = try SealedBox.seal(payload, to: recipients(2), binding: binding)
    let sixteen = try SealedBox.seal(payload, to: recipients(16), binding: binding)
    let parsedPair = try SealedBox(parsing: pair)
    let pairEntries = parsedPair.recipients.map(rawEntry)
    let byteOrdered = try SealedBox.seal(payload, to: recipients(nodes.suffix(2)), binding: binding)
    let byteOrderedEntries = try SealedBox(parsing: byteOrdered).recipients.map(rawEntry)

    func opened(_ name: String, _ description: String, _ box: Data, by recipient: String, _ plaintext: Data)
      throws
      -> VectorCase
    {
      var step = try objects.step(name, box, "opened")
      step.plaintext = plaintext.base64EncodedString()
      var vectorCase = VectorCase(name: name, description: description, steps: [step])
      vectorCase.opening = VectorOpening(recipient: recipient)
      return vectorCase
    }
    func refused(
      _ name: String, _ description: String, _ box: Data, _ expect: String, opening: VectorOpening? = nil
    ) throws -> VectorCase {
      var vectorCase = VectorCase(
        name: name, description: description, steps: [try objects.step(name, box, expect)])
      vectorCase.opening = opening ?? VectorOpening(recipient: "node-00")
      return vectorCase
    }
    func padded(_ length: UInt32, _ body: Data, total: Int, last: UInt8 = 0) throws -> Data {
      var plaintext = withUnsafeBytes(of: length.bigEndian) { Data($0) } + body
      plaintext += Data(count: total - plaintext.count)
      plaintext[plaintext.count - 1] |= last
      return try SealedBox.seal(plaintext: plaintext, to: recipients(1), binding: binding)
    }
    func flipped(_ box: Data, at offset: Int) -> Data {
      var copy = box
      copy[offset] ^= 0x01
      return copy
    }
    func otherBinding(_ change: (inout SealBinding) -> Void) throws -> VectorOpening {
      var changed = binding
      change(&changed)
      return VectorOpening(recipient: "node-00", binding: try VectorBinding(changed))
    }
    func withHeaderBytes(_ box: Data, _ range: Range<Int>, _ bytes: [UInt8]) -> Data {
      var copy = box
      copy.replaceSubrange(range, with: bytes)
      return copy
    }
    let wrappedKeyOffset = 5 + 1 + 7 + 16 + 4 + 1120 + 4
    let contentOffset = wrappedKeyOffset + 48 + 4
    let bucketPayloads = [Data(), Data(repeating: 0x61, count: 1020), Data(repeating: 0x62, count: 1021)]
    let buckets = try bucketPayloads.map { try SealedBox.seal($0, to: recipients(1), binding: binding) }
    let seventeen = (0..<17).map { index in
      RawEntry(
        id: Data("node-\(String(format: "%02d", index))".utf8), prekeyID: pairEntries[0].prekeyID,
        rest: pairEntries[0].rest)
    }

    return [
      try opened("single", "One recipient.", single, by: "node-00", payload),
      try opened("pair-second", "Two recipients, opened by the second.", pair, by: "node-01", payload),
      try opened(
        "sixteen-first", "Sixteen recipients, opened by the first.", sixteen, by: "node-00", payload),
      try opened("sixteen-last", "Sixteen recipients, opened by the last.", sixteen, by: "node-15", payload),
      try opened(
        "empty-payload", "An empty payload: one bucket of 1024 bytes.", buckets[0], by: "node-00", Data()),
      try opened(
        "payload-1020", "1020 bytes: with the length, exactly one bucket.", buckets[1], by: "node-00",
        bucketPayloads[1]),
      try opened(
        "payload-1021", "1021 bytes: two buckets.", buckets[2], by: "node-00", bucketPayloads[2]),
      try refused(
        "not-a-recipient", "Opened by node-01, which is not a recipient.", single,
        "payload_not_for_this_node",
        opening: VectorOpening(recipient: "node-01")),
      try refused(
        "prekey-not-held", "Opened by node-00 after it deleted its prekey.", single, "prekey_not_held",
        opening: VectorOpening(recipient: "node-00", holdsPrekey: false)),
      try refused(
        "suite-below-floor", "Opened under a minimum suite of 2.", single, "suite_below_floor",
        opening: VectorOpening(recipient: "node-00", minimumSuite: 2)),
      try refused(
        "other-purpose", "Opened as an enrollment request.", single, "payload_unseal_failed",
        opening: try otherBinding { $0.purpose = .enrollmentRequest }),
      try refused(
        "other-fleet", "Opened as if carried in another fleet's object.", single, "payload_unseal_failed",
        opening: try otherBinding { $0.fleetID = Fixture.otherFleet }),
      try refused(
        "other-signer", "Opened as if carried in an object signed by agent-1.", single,
        "payload_unseal_failed",
        opening: try otherBinding { $0.signer = .rosterKey("agent-1") }),
      try refused(
        "other-unique-id", "Opened as if carried in another object of the same signer.", single,
        "payload_unseal_failed",
        opening: try otherBinding {
          $0.uniqueID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, 2))
        }
      ),
      try refused(
        "recipient-dropped", "The pair box with node-01's entry removed.",
        rawBox(entries: [pairEntries[0]], content: parsedPair.content), "payload_unseal_failed"),
      try refused(
        "wrap-flipped", "First byte of the wrapped content key flipped.",
        flipped(single, at: wrappedKeyOffset),
        "payload_unseal_failed"),
      try refused(
        "content-flipped", "First byte of the content's ciphertext flipped.",
        flipped(single, at: contentOffset + 12), "payload_unseal_failed"),
      try refused(
        "padding-not-zero", "The last padding byte is 1.",
        try padded(7, Data("payload".utf8), total: 1024, last: 1), "invalid_payload"),
      try refused(
        "length-beyond-plaintext", "The length says 1021 bytes in a 1024-byte plaintext.",
        try padded(1021, Data("payload".utf8), total: 1024), "invalid_payload"),
      try refused(
        "padding-too-long", "A 7-byte payload padded to 2048 bytes.",
        try padded(7, Data("payload".utf8), total: 2048), "invalid_payload"),
      try refused("truncated", "Last byte removed.", single.dropLast(), "invalid_sealed_payload"),
      try refused("trailing-byte", "One zero byte appended.", single + [0], "invalid_sealed_payload"),
      try refused(
        "version-2", "Version 2.", withHeaderBytes(single, 0..<2, [0, 2]), "invalid_sealed_payload"),
      try refused("suite-2", "Suite 2, unknown.", withHeaderBytes(single, 2..<4, [0, 2]), "unknown_suite"),
      try refused(
        "no-recipients", "A recipient count of 0.", rawBox(entries: [], content: parsedPair.content),
        "invalid_sealed_payload"),
      try refused(
        "seventeen-recipients", "Seventeen entries.", rawBox(entries: seventeen, content: parsedPair.content),
        "invalid_sealed_payload"),
      try refused(
        "unsorted", "The pair's entries in descending order.",
        rawBox(entries: pairEntries.reversed(), content: parsedPair.content), "invalid_sealed_payload"),
      try refused(
        "duplicate", "node-00's entry twice.",
        rawBox(entries: [pairEntries[0], pairEntries[0]], content: parsedPair.content),
        "invalid_sealed_payload"),
      try refused(
        "short-encapsulation", "An encapsulation of 1119 bytes.",
        rawBox(
          entries: [
            RawEntry(
              id: pairEntries[0].id, prekeyID: pairEntries[0].prekeyID,
              rest: lengthPrefixed(parsedPair.recipients[0].encapsulation.dropLast())
                + lengthPrefixed(parsedPair.recipients[0].wrappedKey))
          ], content: parsedPair.content), "invalid_sealed_payload"),
      try refused(
        "short-wrap", "A wrapped content key of 47 bytes.",
        rawBox(
          entries: [
            RawEntry(
              id: pairEntries[0].id, prekeyID: pairEntries[0].prekeyID,
              rest: lengthPrefixed(parsedPair.recipients[0].encapsulation)
                + lengthPrefixed(parsedPair.recipients[0].wrappedKey.dropLast()))
          ], content: parsedPair.content), "invalid_sealed_payload"),
      try refused(
        "content-not-whole-buckets", "Content of a nonce, 1023 bytes of ciphertext and a tag.",
        rawBox(entries: [pairEntries[0]], content: Data(count: 12 + 1023 + 16)), "invalid_sealed_payload"),
      try refused(
        "id-with-space", "A recipient id holding a space, which is not a token.",
        rawBox(
          entries: [
            RawEntry(id: Data("node 00".utf8), prekeyID: pairEntries[0].prekeyID, rest: pairEntries[0].rest)
          ],
          content: parsedPair.content), "invalid_sealed_payload"),
      try refused(
        "id-with-delete", "A recipient id holding the byte 0x7F, which is not a token.",
        rawBox(
          entries: [
            RawEntry(
              id: Data("node".utf8) + [0x7F] + Data("00".utf8), prekeyID: pairEntries[0].prekeyID,
              rest: pairEntries[0].rest)
          ],
          content: parsedPair.content), "invalid_sealed_payload"),
      try refused(
        "count-above-entries", "A count of 2 before node-00's entry alone.",
        rawBox(entries: [pairEntries[0]], content: parsedPair.content, count: 2), "invalid_sealed_payload"),
      try refused(
        "count-below-entries", "A count of 1 before both of the pair's entries.",
        rawBox(entries: pairEntries, content: parsedPair.content, count: 1), "invalid_sealed_payload"),
      try opened(
        "byte-order",
        "Recipients node-Z then node-a: ascending as bytes, though not as case-insensitive text.",
        byteOrdered, by: "node-a", payload),
      try refused(
        "text-order",
        "The byte-order box's entries as node-a then node-Z, ascending only as case-insensitive text.",
        rawBox(entries: byteOrderedEntries.reversed(), content: try SealedBox(parsing: byteOrdered).content),
        "invalid_sealed_payload"),
    ]
  }
}

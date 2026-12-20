import Crypto
import Foundation
import Testing

@testable import CerebryteProtocol

// MARK: - Round trips

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [1, 2, 16])
func everyRecipientOpensTheSamePayload(count: Int) throws {
  let nodes = Array(try SealNode.shared.prefix(count))
  let payload = Data("{\"task\":{\"kind\":\"diagnostic\"}}".utf8)
  let box = try SealedBox.seal(payload, to: nodes.map(\.recipient).reversed(), binding: sealBinding)
  let parsed = try SealedBox(parsing: box)
  #expect(
    parsed.recipients.map(\.id) == nodes.map(\.id).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) })
  for node in nodes {
    #expect(try node.open(box) == payload)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func parsingReadsTheHeaderAndReencodesExactly() throws {
  let box = try sealedBox(to: 2)
  let parsed = try SealedBox(parsing: box)
  #expect(parsed.suite == .compositeMLDSA65ECDSAP256)
  #expect(parsed.recipients.map(\.prekeyID) == Array(try SealNode.shared.prefix(2)).map(\.prekeyID))
  #expect(parsed.encoded == box)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func eachSealUsesFreshKeys() throws {
  let first = try SealedBox(parsing: sealedBox(to: 1))
  let second = try SealedBox(parsing: sealedBox(to: 1))
  #expect(first.recipients[0].encapsulation != second.recipients[0].encapsulation)
  #expect(first.content != second.content)
}

/// A box is about 1.2 KB per recipient: an encapsulation of 1120 bytes and a wrapped key of 48.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func entriesHaveTheSuitesFixedLengths() throws {
  let parsed = try SealedBox(parsing: sealedBox(to: 2))
  #expect(parsed.recipients.allSatisfy { $0.encapsulation.count == 1120 && $0.wrappedKey.count == 48 })
}

// MARK: - Opening refusals

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeNotAmongTheRecipientsCannotOpen() throws {
  let box = try sealedBox(to: 2)
  let outsider = try SealNode.shared[2]
  #expect(throws: SealedBoxRejection.notARecipient) { try outsider.open(box) }
  // Holding a recipient's id is not enough without its prekey, and another node's prekey does not open it.
  #expect(throws: SealedBoxRejection.prekeyNotHeld) {
    try SealedBox(parsing: box).open(
      as: try SealNode.shared[0].id, binding: sealBinding, minimumSuite: .compositeMLDSA65ECDSAP256,
      privateKey: { $0 == outsider.prekeyID ? outsider.key : nil })
  }
  #expect(throws: SealedBoxRejection.unsealFailed) {
    try SealedBox(parsing: box).open(
      as: try SealNode.shared[0].id, binding: sealBinding, minimumSuite: .compositeMLDSA65ECDSAP256,
      privateKey: { _ in outsider.key })
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aSuiteBelowTheRostersFloorIsRefused() throws {
  let box = try sealedBox(to: 1)
  #expect(throws: SealedBoxRejection.suiteBelowFloor) {
    try SealNode.shared[0].open(box, minimumSuite: SignatureSuite(rawValue: 2))
  }
}

/// Each part of the binding, changed alone, stops the box opening.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func eachPartOfTheBindingIsBound() throws {
  let box = try sealedBox(to: 1)
  let node = try SealNode.shared[0]
  var changed: [SealBinding] = []
  for purpose in SealPurpose.allCases where purpose != sealBinding.purpose {
    changed.append(sealBinding.with { $0.purpose = purpose })
  }
  changed.append(sealBinding.with { $0.fleetID = Fixture.otherFleet })
  changed.append(sealBinding.with { $0.signer = .rosterKey("agent-1") })
  changed.append(sealBinding.with { $0.signer = .developmentKey })
  changed.append(sealBinding.with { $0.uniqueID = SignedObjectHeader.newUniqueID() })
  for binding in changed {
    #expect(throws: SealedBoxRejection.unsealFailed) { try node.open(box, binding: binding) }
  }
  #expect(try node.open(box) == Data("payload".utf8))
}

/// The content is bound to the whole recipient list: dropping, adding or changing another recipient's entry
/// stops every recipient opening it.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theContentIsBoundToTheRecipientList() throws {
  let box = try SealedBox(parsing: sealedBox(to: 3))
  let first = try SealNode.shared[0]
  let entries = box.recipients.map(rawEntry)
  let content = box.content
  let other = try SealedBox(parsing: sealedBox(to: 3))
  let lists = [
    Array(entries.prefix(2)),
    [entries[0], entries[2]],
    [entries[0], entries[1], rawEntry(other.recipients[2])],
    [
      entries[0], entries[1],
      RawEntry(id: entries[2].id, prekeyID: Data(repeating: 9, count: 16), rest: entries[2].rest),
    ],
  ]
  for list in lists {
    #expect(throws: SealedBoxRejection.unsealFailed) {
      try first.open(rawBox(entries: list, content: content))
    }
  }
  #expect(try first.open(rawBox(entries: entries, content: content)) == Data("payload".utf8))
}

/// A wrap is bound to its own recipient and prekey: an entry moved under another recipient's id does not open.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aWrapIsBoundToItsRecipientAndPrekey() throws {
  let first = try SealNode.shared[0]
  let second = try SealNode.shared[1]
  let box = try SealedBox(parsing: sealedBox(to: 1))
  let moved = RawEntry(
    id: Data(second.id.utf8), prekeyID: first.prekeyID.bytes, rest: rawEntry(box.recipients[0]).rest)
  #expect(throws: SealedBoxRejection.unsealFailed) {
    try SealedBox(parsing: rawBox(entries: [moved], content: box.content)).open(
      as: second.id, binding: sealBinding, minimumSuite: .compositeMLDSA65ECDSAP256,
      privateKey: { _ in first.key })
  }
}

/// No single flipped bit, anywhere in the box, leaves a box that opens; nothing traps.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func noSingleBitFlipOpens() throws {
  let box = try sealedBox(to: 1)
  let node = try SealNode.shared[0]
  for offset in 0..<box.count {
    for bit in 0..<8 {
      var flipped = box
      flipped[offset] ^= UInt8(1 << bit)
      #expect(throws: SealedBoxRejection.self, "byte \(offset) bit \(bit)") { try node.open(flipped) }
    }
  }
}

// MARK: - Parsing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyTruncationAndAnyTrailingByteIsRefused() throws {
  let box = try sealedBox(to: 2)
  for count in 0..<box.count {
    #expect(throws: SealedBoxRejection.invalidSealedPayload) { try SealedBox(parsing: box.prefix(count)) }
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) { try SealedBox(parsing: box + [0]) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func recipientCountsOutsideOneToSixteenAreRefused() throws {
  let box = try SealedBox(parsing: sealedBox(to: 1))
  let entry = rawEntry(box.recipients[0])
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: [], content: box.content))
  }
  let seventeen = (0..<17).map { index in
    RawEntry(
      id: Data("node-\(String(format: "%02d", index))".utf8), prekeyID: entry.prekeyID, rest: entry.rest)
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: seventeen, content: box.content))
  }
  // The count byte says more entries than the box holds, or fewer.
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: [entry], content: box.content, count: 2))
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: seventeen.prefix(2).map { $0 }, content: box.content, count: 1))
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: [entry], content: box.content, count: 255))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func recipientsMustBeInAscendingByteOrderAndEachOnce() throws {
  let box = try SealedBox(parsing: sealedBox(to: 2))
  let entries = box.recipients.map(rawEntry)
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: entries.reversed(), content: box.content))
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: [entries[0], entries[0]], content: box.content))
  }
  // Byte order, not text order: "Z" (0x5A) sorts before "a" (0x61).
  let upper = RawEntry(id: Data("Z".utf8), prekeyID: entries[0].prekeyID, rest: entries[0].rest)
  let lower = RawEntry(id: Data("a".utf8), prekeyID: entries[0].prekeyID, rest: entries[0].rest)
  #expect(throws: Never.self) {
    try SealedBox(parsing: rawBox(entries: [upper, lower], content: box.content))
  }
  #expect(throws: SealedBoxRejection.invalidSealedPayload) {
    try SealedBox(parsing: rawBox(entries: [lower, upper], content: box.content))
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func recipientIdsMustBeTokens() throws {
  let box = try SealedBox(parsing: sealedBox(to: 1))
  let entry = rawEntry(box.recipients[0])
  for id in [Data(), Data("mac 1".utf8), Data([0xEF, 0xBB, 0xBF]) + Data("mac-1".utf8), Data([0x7F])] {
    #expect(throws: SealedBoxRejection.invalidSealedPayload) {
      try SealedBox(
        parsing: rawBox(
          entries: [RawEntry(id: id, prekeyID: entry.prekeyID, rest: entry.rest)], content: box.content))
    }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyVersionOneIsRead() throws {
  let box = try sealedBox(to: 1)
  for version: [UInt8] in [[0, 0], [0, 2], [1, 1], [0xFF, 0xFF]] {
    var changed = box
    changed.replaceSubrange(0..<2, with: version)
    #expect(throws: SealedBoxRejection.invalidSealedPayload) { try SealedBox(parsing: changed) }
  }
}

/// An unknown suite is named as such once the framing parses, whatever its lengths; a malformed frame is not.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anUnknownSuiteIsNamed() throws {
  let box = try sealedBox(to: 1)
  for suite: [UInt8] in [[0, 0], [0, 2], [0xFF, 0xFF]] {
    var changed = box
    changed.replaceSubrange(2..<4, with: suite)
    #expect(throws: SealedBoxRejection.unknownSuite) { try SealedBox(parsing: changed) }
    #expect(throws: SealedBoxRejection.invalidSealedPayload) { try SealedBox(parsing: changed + [0]) }
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func lengthsMustBeTheSuites() throws {
  let box = try SealedBox(parsing: sealedBox(to: 1))
  let recipient = box.recipients[0]
  func entry(encapsulation: Data, wrappedKey: Data) -> RawEntry {
    RawEntry(
      id: Data(recipient.id.utf8), prekeyID: recipient.prekeyID.bytes,
      rest: lengthPrefixed(encapsulation) + lengthPrefixed(wrappedKey))
  }
  let entries = [
    entry(encapsulation: recipient.encapsulation.dropLast(), wrappedKey: recipient.wrappedKey),
    entry(encapsulation: recipient.encapsulation + [0], wrappedKey: recipient.wrappedKey),
    entry(encapsulation: recipient.encapsulation, wrappedKey: recipient.wrappedKey.dropLast()),
    entry(encapsulation: recipient.encapsulation, wrappedKey: recipient.wrappedKey + [0]),
  ]
  for changed in entries {
    #expect(throws: SealedBoxRejection.invalidSealedPayload) {
      try SealedBox(parsing: rawBox(entries: [changed], content: box.content))
    }
  }
  let valid = rawEntry(recipient)
  // Content is a 12-byte nonce, a whole number of 1024-byte buckets (at least one) and a 16-byte tag.
  for content in [
    box.content.dropLast(), box.content + [0], Data(count: 28), Data(count: 28 + 1023),
    Data(count: 28 + 2049),
  ] {
    #expect(throws: SealedBoxRejection.invalidSealedPayload) {
      try SealedBox(parsing: rawBox(entries: [valid], content: content))
    }
  }
  #expect(throws: Never.self) {
    try SealedBox(parsing: rawBox(entries: [valid], content: Data(count: 28 + 2048)))
  }
}

/// Length fields that claim more than the box holds, up to the largest u32, are refused without reading past
/// the end or allocating what they claim.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func overlongLengthFieldsAreRefused() throws {
  let box = try SealedBox(parsing: sealedBox(to: 1))
  let recipient = box.recipients[0]
  let id = Data(recipient.id.utf8)
  let prefix: Data = Data([0, 1, 0, 1, 1, UInt8(id.count)]) + id + recipient.prekeyID.bytes
  let huge = Data([0xFF, 0xFF, 0xFF, 0xFF])
  let encapsulation: Data = lengthPrefixed(recipient.encapsulation)
  let wrappedKey: Data = lengthPrefixed(recipient.wrappedKey)
  let candidates: [Data] = [
    prefix + huge + recipient.encapsulation,
    prefix + encapsulation + huge + recipient.wrappedKey,
    prefix + encapsulation + wrappedKey + huge + box.content,
    Data([0, 1, 0, 1, 1, 0xFF]) + id,
  ]
  for bytes in candidates {
    #expect(throws: SealedBoxRejection.invalidSealedPayload) { try SealedBox(parsing: bytes) }
  }
}

/// Random mutations of valid boxes never trap; whatever still parses re-encodes to exactly its bytes, and nothing
/// but the original opens.
@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: [1, 2, 3] as [UInt64])
func randomlyMutatedBoxesParseStrictly(seed: UInt64) throws {
  var generator = SeededGenerator(state: seed)
  let node = try SealNode.shared[0]
  let box = try sealedBox(to: 2)
  for _ in 0..<300 {
    var mutated = box
    for _ in 0..<Int.random(in: 1...4, using: &generator) {
      let offset = Int.random(in: 0..<max(mutated.count, 1), using: &generator)
      switch Int.random(in: 0..<4, using: &generator) {
      case 0 where !mutated.isEmpty: mutated[offset] = UInt8.random(in: 0...255, using: &generator)
      case 1 where !mutated.isEmpty: mutated.remove(at: offset)
      case 2: mutated.insert(UInt8.random(in: 0...255, using: &generator), at: min(offset, mutated.count))
      default: mutated = mutated.prefix(offset)
      }
    }
    guard mutated != box else { continue }
    if let parsed = try? SealedBox(parsing: mutated) {
      #expect(parsed.encoded == mutated)
    }
    #expect(throws: SealedBoxRejection.self) { try node.open(mutated) }
  }
}

// MARK: - Padding

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [(0, 1024), (1, 1024), (1020, 1024), (1021, 2048), (2044, 2048), (2045, 3072)])
func payloadsArePaddedToTheNextKibibyte(payloadCount: Int, padded: Int) throws {
  let payload = Data((0..<payloadCount).map { UInt8(truncatingIfNeeded: $0 * 7 + 1) })
  let box = try SealedBox.seal(payload, to: [try SealNode.shared[0].recipient], binding: sealBinding)
  #expect(try SealedBox(parsing: box).content.count == 12 + padded + 16)
  #expect(try SealNode.shared[0].open(box) == payload)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func paddingMustBeZerosUpToTheNextKibibyte() throws {
  func padded(_ length: UInt32, _ payload: Data, total: Int) -> Data {
    var plaintext = withUnsafeBytes(of: length.bigEndian) { Data($0) } + payload
    plaintext += Data(count: total - plaintext.count)
    return plaintext
  }
  let payload = Data("payload".utf8)
  var nonZero = padded(7, payload, total: 1024)
  nonZero[1023] = 1
  let cases = [
    nonZero,
    // A length beyond the plaintext.
    padded(1021, payload, total: 1024),
    padded(UInt32.max, payload, total: 1024),
    // Padding past the next multiple: one bucket more than needed.
    padded(7, payload, total: 2048),
    // A length shorter than the payload leaves non-zero bytes in the padding.
    padded(6, payload, total: 1024),
  ]
  for plaintext in cases {
    let box = try SealedBox.seal(
      plaintext: plaintext, to: [try SealNode.shared[0].recipient], binding: sealBinding)
    #expect(throws: SealedBoxRejection.invalidPadding) { try SealNode.shared[0].open(box) }
  }
  let valid = try SealedBox.seal(
    plaintext: padded(7, payload, total: 1024), to: [try SealNode.shared[0].recipient], binding: sealBinding)
  #expect(try SealNode.shared[0].open(valid) == payload)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func paddedSizesStopAtTheLargestContentAU32Holds() {
  #expect(SealedBox.paddedCount(forPayloadCount: 0) == 1024)
  #expect(SealedBox.paddedCount(forPayloadCount: -1) == nil)
  #expect(SealedBox.paddedCount(forPayloadCount: .max) == nil)
  let largest = SealedBox.maximumPlaintextCount
  #expect(largest % 1024 == 0 && largest + 28 <= Int(UInt32.max) && largest + 1024 + 28 > Int(UInt32.max))
  #expect(SealedBox.paddedCount(forPayloadCount: largest - 4) == largest)
  #expect(SealedBox.paddedCount(forPayloadCount: largest - 3) == nil)
}

// MARK: - Sealing refusals

@Test(.timeLimit(.minutes(1)), .diagRecorded) func sealingNeedsOneToSixteenDistinctRecipients() throws {
  let payload = Data("payload".utf8)
  #expect(throws: SealingError.noRecipients) { try SealedBox.seal(payload, to: [], binding: sealBinding) }
  #expect(throws: SealingError.tooManyRecipients) {
    try SealedBox.seal(payload, to: try SealNode.shared.map(\.recipient), binding: sealBinding)
  }
  let node = try SealNode.shared[0]
  let again = SealRecipient(
    id: node.id, prekeyID: try SealNode.shared[1].prekeyID,
    publicKey: try SealNode.shared[1].key.xwing.publicKey)
  #expect(throws: SealingError.duplicateRecipient) {
    try SealedBox.seal(payload, to: [node.recipient, again], binding: sealBinding)
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aBindingWhoseSignerCannotBeEncodedIsRefused() throws {
  let binding = sealBinding.with { $0.signer = .rosterKey(String(repeating: "a", count: 256)) }
  #expect(throws: SealingError.invalidBinding) {
    try SealedBox.seal(Data(), to: [try SealNode.shared[0].recipient], binding: binding)
  }
  let box = try sealedBox(to: 1)
  #expect(throws: SealedBoxRejection.unsealFailed) { try SealNode.shared[0].open(box, binding: binding) }
}

// MARK: - Binding encoding

/// The binding is laid out as docs/spec/sealed-box.md says, independently of the encoder.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theBindingEncodingFollowsTheSpec() throws {
  let encoded = try #require(sealBinding.encoded)
  let context = Data("cerebryte/v1/seal/job-payload".utf8)
  let signer = Data([0x01, UInt8("laptop".utf8.count)]) + Data("laptop".utf8)
  #expect(
    encoded == Data([UInt8(context.count)]) + context + Fixture.fleet.bytes + signer
      + sealBinding.uniqueID.bytes)
  let prekeyID = try SealNode.shared[0].prekeyID
  #expect(
    sealBinding.wrapContext(encoded, recipient: "mac-1", prekeyID: prekeyID)
      == encoded + Data([5]) + Data("mac-1".utf8) + prekeyID.bytes)
  let header = Data([1, 2, 3])
  #expect(sealBinding.contentContext(encoded, header: header) == encoded + Data(SHA256.hash(data: header)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func prekeyPrivateKeysComeFromTheirSeeds() throws {
  let key = try PrekeyPrivateKey()
  let reloaded = try PrekeyPrivateKey(seed: key.seed)
  #expect(reloaded.publicKeyRepresentation == key.publicKeyRepresentation)
  #expect(key.publicKeyRepresentation.count == PrekeyPrivateKey.publicKeyCount)
  #expect(throws: PrekeyKeyError.malformed) { try PrekeyPrivateKey(seed: key.seed.dropLast()) }
  #expect("\(key)" == "PrekeyPrivateKey(redacted)")
}

// MARK: - Helpers

let sealBinding = SealBinding(
  purpose: .jobPayload, fleetID: Fixture.fleet, signer: .rosterKey("laptop"),
  uniqueID: UUID(uuid: (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16)))

extension SealBinding {
  func with(_ change: (inout SealBinding) -> Void) -> SealBinding {
    var copy = self
    change(&copy)
    return copy
  }
}

/// A node with a prekey: its roster id, the prekey's id and its private key.
struct SealNode: Sendable {
  let id: String
  let prekeyID: UUID
  let key: PrekeyPrivateKey

  var recipient: SealRecipient { SealRecipient(id: id, prekeyID: prekeyID, publicKey: key.xwing.publicKey) }

  /// Seventeen nodes, one more than a box may hold, with keys generated once per process.
  static var shared: [SealNode] {
    get throws { try generated.get() }
  }

  private static let generated = Result {
    try (0..<17).map { index in
      SealNode(
        id: "node-\(String(format: "%02d", index))", prekeyID: SignedObjectHeader.newUniqueID(),
        key: try PrekeyPrivateKey())
    }
  }

  func open(
    _ box: Data, binding: SealBinding = sealBinding, minimumSuite: SignatureSuite = .compositeMLDSA65ECDSAP256
  ) throws -> Data {
    try SealedBox(parsing: box).open(
      as: id, binding: binding, minimumSuite: minimumSuite, privateKey: { $0 == prekeyID ? key : nil })
  }
}

func sealedBox(to count: Int, payload: Data = Data("payload".utf8)) throws -> Data {
  try SealedBox.seal(payload, to: try SealNode.shared.prefix(count).map(\.recipient), binding: sealBinding)
}

/// A recipient entry as bytes, written independently of the encoder: the id, the prekey id, and the
/// length-prefixed encapsulation and wrapped key.
struct RawEntry {
  var id: Data
  var prekeyID: Data
  var rest: Data
}

func rawEntry(_ recipient: SealedBox.Recipient) -> RawEntry {
  RawEntry(
    id: Data(recipient.id.utf8), prekeyID: recipient.prekeyID.bytes,
    rest: lengthPrefixed(recipient.encapsulation) + lengthPrefixed(recipient.wrappedKey))
}

/// Version 1, suite 1, the count (the number of entries unless given), the entries and the content.
func rawBox(entries: [RawEntry], content: Data, count: Int? = nil) -> Data {
  var bytes = Data([0, 1, 0, 1, UInt8(count ?? entries.count)])
  for entry in entries {
    bytes += Data([UInt8(entry.id.count)]) + entry.id + entry.prekeyID + entry.rest
  }
  return bytes + lengthPrefixed(content)
}

func lengthPrefixed(_ data: Data) -> Data {
  withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
}

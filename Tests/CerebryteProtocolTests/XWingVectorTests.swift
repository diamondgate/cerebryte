import Crypto
import Foundation
import Testing

@testable import CerebryteProtocol

// X-Wing KEM vectors (spec/vectors/xwing.json): the public key a seed expands to, and the shared secret each
// ciphertext decapsulates to, an altered one included. The engine cannot fix its encapsulation randomness, so it
// checks every ciphertext by decapsulating. The draft cases are copied from the draft's spec/test-vectors.json and
// the rest are made with the engine's own CryptoKit calls. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 CEREBRYTE_XWING_DRAFT_VECTORS=<that file> swift test --filter writeXWing
// A file whose cases are unchanged and still pass is left as it is.

@Test(.timeLimit(.minutes(1))) func xwingVectorsPassAsSpecified() throws {
  #expect(try XWingVectorFile.load().mismatches() == [])
}

/// The draft's cases with their encapsulation seeds, the engine's, and the draft's first ciphertext with one byte of
/// its ML-KEM part flipped, which gives another secret.
@Test(.timeLimit(.minutes(1))) func xwingVectorsHoldEveryKindOfCase() throws {
  let file = try XWingVectorFile.load()
  let cases = Dictionary(file.cases.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
  #expect(cases.count == file.cases.count)
  for name in XWingVectorGenerator.draftNames {
    #expect(cases[name]?.encapsulationSeed != nil, "no draft case \(name)")
  }
  for name in XWingVectorGenerator.engineNames { #expect(cases[name] != nil, "no engine case \(name)") }
  let draft = try #require(cases[XWingVectorGenerator.draftNames[0]])
  let rejection = try #require(cases[XWingVectorGenerator.rejectionName])
  #expect(rejection.seed == draft.seed)
  let original = try decodedBase64(draft.ciphertext)
  let altered = try decodedBase64(rejection.ciphertext)
  #expect(altered.count == original.count)
  #expect(original.indices.filter { original[$0] != altered[$0] } == [XWingVectorGenerator.flipped])
  #expect(XWingVectorGenerator.flipped < XWingVectorFile.mlkemCiphertextCount)
  #expect(rejection.sharedSecret != draft.sharedSecret)
}

@Test(
  .timeLimit(.minutes(1)),
  .enabled(
    if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1"
      && ProcessInfo.processInfo.environment["CEREBRYTE_XWING_DRAFT_VECTORS"] != nil)
)
func writeXWingVectors() throws {
  let draft = try #require(ProcessInfo.processInfo.environment["CEREBRYTE_XWING_DRAFT_VECTORS"])
  let generated = try XWingVectorGenerator(draftVectors: URL(fileURLWithPath: draft)).file()
  let found = try generated.mismatches()
  guard found.isEmpty else { throw VectorError(description: found.joined(separator: "; ")) }
  if let existing = try? XWingVectorFile.load(),
    try encodedVector(existing.manifest) == encodedVector(generated.manifest),
    try existing.mismatches().isEmpty
  {
    return
  }
  try encodedVector(generated).write(to: XWingVectorFile.url)
}

// MARK: - File format

struct XWingVectorFile: Codable {
  static let url = vectorURL("xwing.json")
  static let ciphertextCount = 1120
  /// Bytes of the ML-KEM-768 ciphertext, which comes first in an X-Wing ciphertext; the X25519 share follows.
  static let mlkemCiphertextCount = 1088
  static let encapsulationSeedCount = 64

  var description: String
  var cases: [XWingVectorCase]

  static func load() throws -> XWingVectorFile {
    try JSONDecoder().decode(XWingVectorFile.self, from: Data(contentsOf: url))
  }

  /// The file without the engine cases' bytes, which change each time it is generated: what changes when the
  /// cases do.
  var manifest: XWingVectorFile {
    var copy = self
    for index in copy.cases.indices where XWingVectorGenerator.engineNames.contains(copy.cases[index].name) {
      copy.cases[index].seed = ""
      copy.cases[index].publicKey = ""
      copy.cases[index].ciphertext = ""
      copy.cases[index].sharedSecret = ""
    }
    return copy
  }

  /// One line per case whose public key or shared secret differs from the file, or whose bytes are malformed; empty
  /// when all match.
  func mismatches() throws -> [String] {
    var found: [String] = []
    for vectorCase in cases {
      let key = try PrekeyPrivateKey(seed: decodedBase64(vectorCase.seed))
      if key.publicKeyRepresentation.base64EncodedString() != vectorCase.publicKey {
        found.append("\(vectorCase.name): public key")
      }
      let ciphertext = try decodedBase64(vectorCase.ciphertext)
      if ciphertext.count != Self.ciphertextCount { found.append("\(vectorCase.name): ciphertext length") }
      if let seed = vectorCase.encapsulationSeed,
        try decodedBase64(seed).count != Self.encapsulationSeedCount
      {
        found.append("\(vectorCase.name): encapsulation seed length")
      }
      do {
        if try secret(key.xwing.decapsulate(ciphertext)).base64EncodedString() != vectorCase.sharedSecret {
          found.append("\(vectorCase.name): shared secret")
        }
      } catch {
        found.append("\(vectorCase.name): decapsulation failed")
      }
    }
    return found
  }
}

/// A key's 32-byte seed and the public key it expands to, and a ciphertext to that key and the secret it
/// decapsulates to. A draft case also has the 64-byte seed its ciphertext was encapsulated with.
struct XWingVectorCase: Codable {
  var name: String
  var description: String
  var seed: String
  var publicKey: String
  var encapsulationSeed: String?
  var ciphertext: String
  var sharedSecret: String

  enum CodingKeys: String, CodingKey {
    case name, description, seed
    case publicKey = "public_key"
    case encapsulationSeed = "encapsulation_seed"
    case ciphertext
    /// The draft's name for the shared secret.
    case sharedSecret = "ss"
  }
}

// MARK: - Generator

/// Builds the file from the draft's test vectors, fresh engine cases and the implicit rejection of the draft's first
/// ciphertext with one byte flipped.
struct XWingVectorGenerator {
  static let draftNames = ["draft-1", "draft-2", "draft-3"]
  static let engineNames = ["engine-1", "engine-2", "engine-3"]
  static let rejectionName = "implicit-rejection"
  /// The byte of draft-1's ciphertext the rejection case flips: the first, in the ML-KEM part.
  static let flipped = 0

  /// The draft's spec/test-vectors.json: hex `seed`, `sk`, `pk`, `eseed`, `ct` and `ss` for each case.
  private struct DraftCase: Decodable {
    var seed: String
    var pk: String
    var eseed: String
    var ct: String
    var ss: String
  }

  private let draft: [DraftCase]

  init(draftVectors: URL) throws {
    draft = try JSONDecoder().decode([DraftCase].self, from: Data(contentsOf: draftVectors))
    guard draft.count == Self.draftNames.count else { throw VectorError(description: "draft case count") }
  }

  func file() throws -> XWingVectorFile {
    let drafts = try zip(Self.draftNames, draft).enumerated().map { index, pair in
      XWingVectorCase(
        name: pair.0, description: "The draft's test vector \(index + 1).",
        seed: try decodedHex(pair.1.seed).base64EncodedString(),
        publicKey: try decodedHex(pair.1.pk).base64EncodedString(),
        encapsulationSeed: try decodedHex(pair.1.eseed).base64EncodedString(),
        ciphertext: try decodedHex(pair.1.ct).base64EncodedString(),
        sharedSecret: try decodedHex(pair.1.ss).base64EncodedString())
    }
    let engine = try Self.engineNames.map { name in
      let key = try PrekeyPrivateKey()
      let encapsulation = try key.xwing.publicKey.encapsulate()
      return XWingVectorCase(
        name: name,
        description: "A fresh key, and an encapsulation to it, both made by the engine's CryptoKit calls.",
        seed: key.seed.base64EncodedString(), publicKey: key.publicKeyRepresentation.base64EncodedString(),
        ciphertext: encapsulation.encapsulated.base64EncodedString(),
        sharedSecret: secret(encapsulation.sharedSecret).base64EncodedString())
    }
    var altered = try decodedBase64(drafts[0].ciphertext)
    altered[Self.flipped] ^= 0x01
    let key = try PrekeyPrivateKey(seed: decodedBase64(drafts[0].seed))
    let rejection = XWingVectorCase(
      name: Self.rejectionName,
      description: [
        "draft-1's key, and its ciphertext with the first byte XOR 0x01. Decapsulation returns this secret, not an",
        "error.",
      ].joined(separator: " "),
      seed: drafts[0].seed, publicKey: drafts[0].publicKey, ciphertext: altered.base64EncodedString(),
      sharedSecret: try secret(key.xwing.decapsulate(altered)).base64EncodedString())
    return XWingVectorFile(description: Self.description, cases: drafts + engine + [rejection])
  }

  static let description = [
    "X-Wing KEM vectors (docs/spec/sealed-box.md, Test vectors): ML-KEM-768 with X25519, the KEM of suite 1",
    "(HPKE KEM 0x647a), as draft-connolly-cfrg-xwing-kem-06 defines it",
    "(https://datatracker.ietf.org/doc/html/draft-connolly-cfrg-xwing-kem-06). Values are base64. For each case,",
    "expand the 32-byte seed to the key pair, as the draft's GenerateKeyPairDerand does, and check that its",
    "1216-byte public key is public_key; then decapsulate the 1120-byte ciphertext with it and check that the",
    "32-byte shared secret it gives is ss, the draft's name for it. draft-1 to draft-3 are the draft's own test",
    "vectors (its Appendix C), byte for byte: spec/test-vectors.json of",
    "https://github.com/dconnolly/draft-connolly-cfrg-xwing-kem at tag draft-connolly-cfrg-xwing-kem-06, where",
    "they are hex, and where seed is also given as sk. The file is",
    "identical at tag draft-connolly-cfrg-xwing-kem-11. They also give the draft's eseed as encapsulation_seed:",
    "an implementation that can fix its encapsulation randomness also checks that EncapsulateDerand(public_key,",
    "encapsulation_seed) gives ciphertext and ss. engine-1 to engine-3 were made by the engine's own",
    "calls to CryptoKit, whose encapsulation randomness cannot be fixed: a fresh key, whose seed is recorded, and",
    "an encapsulation to its public key, which gave the ciphertext and the shared secret. implicit-rejection is",
    "draft-1's key and ciphertext with the first byte, in the ML-KEM part, XOR 0x01. Through ML-KEM's implicit",
    "rejection, decapsulating it gives a 32-byte secret, not an error; ss is the secret CryptoKit",
    "returns, and an implementation must return the same secret, not fail. Keys are throwaway.",
  ].joined(separator: " ")
}

private func decodedBase64(_ value: String) throws -> Data {
  guard let data = Data(base64Encoded: value) else { throw VectorError(description: "not base64") }
  return data
}

/// Lowercase hex, as the draft gives its vectors.
private func decodedHex(_ value: String) throws -> Data {
  let digits = Array("0123456789abcdef".utf8)
  let nibbles = value.utf8.compactMap { digits.firstIndex(of: $0).map(UInt8.init) }
  guard nibbles.count == value.utf8.count, nibbles.count.isMultiple(of: 2) else {
    throw VectorError(description: "not hex")
  }
  return Data(stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] << 4 | nibbles[$0 + 1] })
}

private func secret(_ key: SymmetricKey) -> Data { key.withUnsafeBytes { Data($0) } }

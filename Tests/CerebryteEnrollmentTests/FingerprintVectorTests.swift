import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteEnrollment

// Fingerprint vectors (spec/vectors/enrollment-fingerprint.json): the hashed input byte for byte, the words, and
// typed words the authority accepts or refuses.

@Test(.timeLimit(.minutes(1)), .diagRecorded) func fingerprintVectorsCheckAsSpecified() throws {
  let mismatches = try FingerprintVectorFile.load(FingerprintVectorFile.name).mismatches()
  #expect(mismatches.isEmpty, "\(mismatches)")
}

@Test(.timeLimit(.minutes(1)), .diagRecorded, .enabled(if: writesVectors)) func writeFingerprintVectors() throws {
  try FingerprintVectorGenerator().file().write(to: FingerprintVectorFile.name)
}

struct FingerprintVectorFile: EnrollmentVectorDocument {
  static let name = "enrollment-fingerprint.json"

  var description: String
  var cases: [FingerprintCase]
  var typed: [TypedCase]

  var manifest: FingerprintVectorFile {
    var copy = self
    for index in copy.cases.indices {
      copy.cases[index].signer = ""
      copy.cases[index].console = copy.cases[index].console.map { _ in "" }
      copy.cases[index].identity = ""
      copy.cases[index].presence = copy.cases[index].presence.map { _ in "" }
      copy.cases[index].input = ""
      copy.cases[index].words = []
      copy.cases[index].shownWords = []
      copy.cases[index].typedWords = []
    }
    return copy
  }

  func mismatches() throws -> [String] {
    var found: [String] = []
    for vectorCase in cases {
      let input = EnrollmentFingerprint.input(
        fleetID: vectorCase.fleetID, authorityKey: try decodeBase64(vectorCase.signer, "signer"),
        consolePresenceKey: try vectorCase.console.map { try decodeBase64($0, "console") },
        kind: IdentityKind(rawValue: vectorCase.kind) ?? .agent, id: vectorCase.id,
        identityKey: try decodeBase64(vectorCase.identity, "identity"),
        presenceKey: try vectorCase.presence.map { try decodeBase64($0, "presence") })
      if input.hex != vectorCase.input { found.append("\(vectorCase.name): input differs") }
      let fingerprint = EnrollmentFingerprint(input: input)
      if fingerprint.words != vectorCase.words { found.append("\(vectorCase.name): words differ") }
      if fingerprint.shownByAuthority.words != vectorCase.shownWords {
        found.append("\(vectorCase.name): shown words differ")
      }
      if fingerprint.typedWords != vectorCase.typedWords {
        found.append("\(vectorCase.name): typed words differ")
      }
    }
    for typedCase in typed
    where EnrollmentFingerprint.matches(typedCase.typed, typedCase.typedWords) != typedCase.matches {
      found.append("typed \(typedCase.name): expected \(typedCase.matches)")
    }
    return found
  }
}

struct FingerprintCase: Codable {
  var name: String
  var description: String
  var fleetID: UUID
  /// The authority's identity key.
  var signer: String
  /// The approving console's presence key; absent under the development key.
  var console: String?
  var kind: String
  var id: String
  var identity: String
  var presence: String?
  /// The hashed bytes, hex.
  var input: String
  var words: [String]
  /// What the authority shows: the first two groups.
  var shownWords: [String]
  /// What the operator types from the device: the last two groups.
  var typedWords: [String]

  enum CodingKeys: String, CodingKey {
    case name, description
    case fleetID = "fleet_id"
    case signer, console, kind, id, identity, presence, input, words
    case shownWords = "shown_words"
    case typedWords = "typed_words"
  }
}

struct TypedCase: Codable {
  var name: String
  /// The fingerprint's last two groups, which the text is checked against.
  var typedWords: [String]
  var typed: String
  var matches: Bool

  enum CodingKeys: String, CodingKey {
    case name
    case typedWords = "typed_words"
    case typed, matches
  }
}

struct FingerprintVectorGenerator {
  func file() throws -> FingerprintVectorFile {
    let fleet = try Fleet(trust: .production)
    let vault = fleet.key(Fleet.vault).publicKey.rawRepresentation
    let console = fleet.consolePresenceKey.publicKey.rawRepresentation
    let device = try AuthorityFixture.deviceKey.get().publicKey.rawRepresentation
    let presence = try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation
    let development = fleet.developmentKey.publicKey.rawRepresentation
    func vectorCase(
      _ name: String, _ description: String, signer: Data = vault, console: Data? = console,
      kind: IdentityKind = .node, id: String = AuthorityFixture.deviceID, presence: Data? = nil
    ) -> FingerprintCase {
      let input = EnrollmentFingerprint.input(
        fleetID: Fleet.fleetID, authorityKey: signer, consolePresenceKey: console, kind: kind, id: id,
        identityKey: device, presenceKey: presence)
      return FingerprintCase(
        name: name, description: description, fleetID: Fleet.fleetID, signer: signer.base64EncodedString(),
        console: console?.base64EncodedString(), kind: kind.rawValue, id: id,
        identity: device.base64EncodedString(),
        presence: presence?.base64EncodedString(), input: input.hex,
        words: EnrollmentFingerprint(input: input).words,
        shownWords: EnrollmentFingerprint(input: input).shownByAuthority.words,
        typedWords: EnrollmentFingerprint(input: input).typedWords)
    }
    let words = ["kit", "kite", "able", "zoo", "abandon", "wrist"]
    func typedCase(_ name: String, _ typed: String, _ matches: Bool) -> TypedCase {
      TypedCase(name: name, typedWords: words, typed: typed, matches: matches)
    }
    return FingerprintVectorFile(
      description:
        "Enrollment fingerprints (docs/spec/enrollment.md). For each case, build the input from the fields (keys are base64, absent optional keys are absent), check it against input (hex), and take SHA-256's first 132 bits, 11 at a time, most significant first, as indices into the BIP-39 English list; the authority shows the first six (shown_words), and the operator types the last six from the device (typed_words). For each typed case, check whether the typed text matches the last two groups: six whole words in order, any whitespace between and around them, only A-Z folded to lowercase, then compared as UTF-8 bytes.",
      cases: [
        vectorCase("vault-node", "A vault node's authority, with its console."),
        vectorCase("development", "The development key, with no console.", signer: development, console: nil),
        vectorCase("presence-key", "The device has a presence key too.", presence: presence),
        vectorCase("agent", "Another kind.", kind: .agent, id: "agent-1"),
        vectorCase("longest-id", "A 255-byte id.", id: String(repeating: "m", count: 255)),
      ],
      typed: [
        typedCase("exact", "kit kite able zoo abandon wrist", true),
        typedCase("uppercase", "KIT KITE ABLE ZOO ABANDON WRIST", true),
        typedCase("mixed-case", "Kit kItE ablE zoO Abandon wRist", true),
        typedCase("whitespace", " \tkit\n kite\u{00A0}able  zoo abandon\twrist\r\n", true),
        typedCase("last-group-only", "zoo abandon wrist", false),
        typedCase("first-of-the-two-only", "kit kite able", false),
        typedCase("groups-swapped", "zoo abandon wrist kit kite able", false),
        typedCase("reordered", "kite kit able zoo abandon wrist", false),
        typedCase("five-words", "kit kite able zoo abandon", false),
        typedCase("seven-words", "kit kite able zoo abandon wrist wrist", false),
        typedCase("joined", "kitkiteablezooabandonwrist", false),
        typedCase("hyphenated", "kit-kite-able-zoo-abandon-wrist", false),
        typedCase("punctuated", "kit, kite, able, zoo, abandon, wrist", false),
        typedCase("word-repeated", "kit kit able zoo abandon wrist", false),
        typedCase("empty", "", false),
        typedCase("kelvin-sign", "\u{212A}it kite able zoo abandon wrist", false),
        typedCase("cyrillic-a", "kit kite \u{0430}ble zoo abandon wrist", false),
        typedCase("combining-accent", "kit kite a\u{0301}ble zoo abandon wrist", false),
        typedCase("fullwidth", "\u{FF4B}it kite able zoo abandon wrist", false),
      ])
  }
}

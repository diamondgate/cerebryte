import CerebryteProtocol
import CerebryteTestSupport
import Crypto
import Foundation
import Testing

@testable import CerebryteEnrollment

// MARK: - Word list

/// The embedded list is byte for byte the BIP-39 English list: its SHA-256, one word per line with a final newline,
/// is the published file's.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theWordListIsTheBIP39EnglishList() {
  let words = FingerprintWords.english
  #expect(words.count == 2048)
  let file = Data((words.joined(separator: "\n") + "\n").utf8)
  #expect(
    Data(SHA256.hash(data: file)).hex == "2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda")
  #expect(words == words.sorted())
  #expect(Set(words.map { $0.prefix(4) }).count == 2048)
  #expect(
    words.allSatisfy { word in
      (3...8).contains(word.utf8.count) && word.utf8.allSatisfy { (0x61...0x7A).contains($0) }
    })
}

// MARK: - Fingerprint

/// Twelve words from the first 132 bits of the digest, 11 bits each, most significant first; four groups of three.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theFingerprintIsTwelveWordsFromTheDigest() throws {
  let fixture = try AuthorityFixture()
  let claim = try fixture.claim().claim
  let fingerprint = claim.fingerprint(
    authorityKey: fixture.key.publicKey, consolePresenceKey: fixture.fleet.consolePresenceKey.publicKey)
  let digest = Data(
    SHA256.hash(
      data: claim.fingerprintInput(
        authorityKey: fixture.key.publicKey, consolePresenceKey: fixture.fleet.consolePresenceKey.publicKey)))
  var bits = digest.flatMap { byte in (0..<8).reversed().map { (byte >> $0) & 1 } }
  bits.removeLast(256 - 132)
  let indices = stride(from: 0, to: 132, by: 11).map { start in
    bits[start..<start + 11].reduce(0) { $0 << 1 | Int($1) }
  }
  #expect(fingerprint.words == indices.map { FingerprintWords.english[$0] })
  #expect(fingerprint.groups.count == 4 && fingerprint.groups.allSatisfy { $0.count == 3 })
  #expect(fingerprint.groups.flatMap { $0 } == fingerprint.words)
  #expect(fingerprint.typedWords == Array(fingerprint.words.suffix(6)))
  #expect(fingerprint.typedWords == Array(fingerprint.groups[2...].joined()))
}

/// The input of docs/spec/enrollment.md, "Fingerprint", byte for byte.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theFingerprintInputIsLaidOutAsSpecified() throws {
  let fixture = try AuthorityFixture()
  let presence = try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation
  let claim = try fixture.claim(
    presenceKey: RosterPublicKey(publicKey: presence, protection: AuthorityFixture.hardware)
  ).claim
  let authority = fixture.key.publicKey.rawRepresentation
  let console = fixture.fleet.consolePresenceKey.publicKey.rawRepresentation
  func long(_ data: Data) -> Data { withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data }
  func short(_ text: String) -> Data { Data([UInt8(text.utf8.count)]) + Data(text.utf8) }
  var expected = short("cerebryte/v1/enrollment/fingerprint")
  expected.append(withUnsafeBytes(of: Fleet.fleetID.uuid) { Data($0) })
  expected.append(long(authority))
  expected.append(1)
  expected.append(long(console))
  expected.append(short("node"))
  expected.append(short(AuthorityFixture.deviceID))
  expected.append(long(claim.identityKey.publicKey))
  expected.append(1)
  expected.append(long(presence))
  #expect(
    claim.fingerprintInput(
      authorityKey: fixture.key.publicKey, consolePresenceKey: fixture.fleet.consolePresenceKey.publicKey)
      == expected)
  let development = try fixture.claim().claim.fingerprintInput(
    authorityKey: fixture.key.publicKey, consolePresenceKey: nil)
  #expect(development.contains(Data([0]) + short("node")))
}

/// Changing any one input changes the words; nothing else the claim carries does.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func everyInputChangesTheFingerprint() throws {
  let fixture = try AuthorityFixture()
  let authority = fixture.key.publicKey
  let console = fixture.fleet.consolePresenceKey.publicKey
  let other = try AuthorityFixture.otherKey.get().publicKey
  let presence = RosterPublicKey(
    publicKey: try AuthorityFixture.devicePresenceKey.get().publicKey.rawRepresentation,
    protection: AuthorityFixture.hardware)
  let requestID = SignedObjectHeader.newUniqueID()
  let reply = try PrekeyPrivateKey().publicKeyRepresentation
  let base = try fixture.claim(requestID: requestID, replyKey: reply).claim
  let words = base.fingerprint(authorityKey: authority, consolePresenceKey: console).words
  let variants: [[String]] = [
    try fixture.claim(fleetID: Fleet.otherFleetID, requestID: requestID, replyKey: reply)
      .claim.fingerprint(authorityKey: authority, consolePresenceKey: console).words,
    base.fingerprint(authorityKey: other, consolePresenceKey: console).words,
    base.fingerprint(authorityKey: authority, consolePresenceKey: other).words,
    base.fingerprint(authorityKey: authority, consolePresenceKey: nil).words,
    try fixture.claim(requestID: requestID, kind: .agent, replyKey: reply)
      .claim.fingerprint(authorityKey: authority, consolePresenceKey: console).words,
    try fixture.claim(requestID: requestID, id: "mac-10", replyKey: reply)
      .claim.fingerprint(authorityKey: authority, consolePresenceKey: console).words,
    try fixture.claim(requestID: requestID, identityKey: other.rawRepresentation, replyKey: reply)
      .claim.fingerprint(authorityKey: authority, consolePresenceKey: console).words,
    try fixture.claim(requestID: requestID, presenceKey: presence, replyKey: reply)
      .claim.fingerprint(authorityKey: authority, consolePresenceKey: console).words,
  ]
  for variant in variants { #expect(variant != words) }
  #expect(Set(variants.map { $0.joined(separator: " ") }).count == variants.count)
  // The request id, the token and the reply key are not shown to the operator.
  #expect(
    try fixture.claim(token: EnrollmentToken()).claim.fingerprint(
      authorityKey: authority, consolePresenceKey: console
    )
    .words == words)
}

/// Both sides compute the same words: the device from what it sent, the authority from what it opened.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDeviceAndTheAuthorityShowTheSameWords() throws {
  for trust in [Fleet.Trust.production, .development] {
    let fixture = try AuthorityFixture(trust: trust)
    let pending = try fixture.pending()
    let received = try fixture.check(pending.envelope)
    let console = trust == .production ? fixture.fleet.consolePresenceKey.publicKey : nil
    #expect(
      pending.fingerprint
        == received.claim.fingerprint(authorityKey: fixture.key.publicKey, consolePresenceKey: console))
  }
}

/// The words are secret until approval: they stay out of logs, string interpolation and dump().
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theWordsAreKeptOutOfLogs() throws {
  let fingerprint = try AuthorityFixture().pending().fingerprint
  #expect("\(fingerprint)" == "EnrollmentFingerprint(redacted)")
  #expect(String(reflecting: fingerprint) == "EnrollmentFingerprint(redacted)")
  #expect(Mirror(reflecting: fingerprint).children.isEmpty)
  let shown = fingerprint.shownByAuthority
  #expect("\(shown)" == "AuthorityFingerprint(redacted)")
  #expect(String(reflecting: shown) == "AuthorityFingerprint(redacted)")
  #expect(Mirror(reflecting: shown).children.isEmpty)
}

/// The authority shows only the first two groups. The last two, which the operator types from the device, it never
/// shows: they are not in what it returns.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theAuthorityShowsOnlyTheFirstTwoGroups() throws {
  let fingerprint = try AuthorityFixture().pending().fingerprint
  let shown = fingerprint.shownByAuthority
  #expect(AuthorityFingerprint.wordCount == 6)
  #expect(shown.words == Array(fingerprint.words.prefix(6)))
  #expect(shown.groups == Array(fingerprint.groups.prefix(2)))
}

// MARK: - The typed words

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theTypedWordsMatchWholeWordsInAnyCaseAndSpacing() throws {
  let fingerprint = try AuthorityFixture().pending().fingerprint
  let last = fingerprint.typedWords
  let joined = last.joined(separator: " ")
  let spaced: String = " \t" + last.joined(separator: "\n  ") + " "
  let capitalized: [String] = last.map { (word: String) -> String in
    let first: String = word.prefix(1).uppercased()
    let rest = String(word.dropFirst())
    return first + rest
  }
  let accepted: [String] = [joined, joined.uppercased(), spaced, capitalized.joined(separator: "\u{00A0}")]
  for typed in accepted {
    #expect(fingerprint.matchesTypedWords(typed), "\(typed.debugDescription)")
  }
  let shortened: [String] = last.map { (word: String) -> String in String(word.dropLast()) }
  var refused: [String] = ["", fingerprint.groups[0].joined(separator: " ")]
  refused.append(fingerprint.groups[3].joined(separator: " "))
  refused.append(String(joined.dropLast()))
  refused.append(joined + " abandon")
  refused.append(Array(last.dropLast()).joined(separator: " "))
  refused.append(shortened.joined(separator: " "))
  refused.append(contentsOf: ["", "-", ", "].map { last.joined(separator: $0) })
  for typed in refused {
    #expect(!fingerprint.matchesTypedWords(typed), "\(typed.debugDescription)")
  }
}

/// Whitespace is the Unicode White_Space property of each scalar: a character that only starts with a space, such as
/// a space with a combining accent, is not whitespace, and neither is a zero-width space.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func whitespaceIsEachScalarsWhiteSpaceProperty() {
  let group = ["able", "about", "above"]
  for separator in ["\u{3000}", "\u{0085}", "\u{2028}", "\u{000B}", "\u{1680}", "\r\n"] {
    #expect(EnrollmentFingerprint.matches(["able", "about", "above"].joined(separator: separator), group))
  }
  for typed in ["able \u{0301}about above", "able\u{200B}about above", "able\u{180E}about above"] {
    #expect(!EnrollmentFingerprint.matches(typed, group), "\(typed.debugDescription)")
  }
}

/// Order counts: the same words in another order are another group.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theTypedWordsAreMatchedInOrder() {
  #expect(EnrollmentFingerprint.matches("able about above", ["able", "about", "above"]))
  #expect(!EnrollmentFingerprint.matches("above about able", ["able", "about", "above"]))
}

/// Only ASCII letters are folded: a character whose Unicode lowercase is an ASCII letter, such as the Kelvin sign,
/// or a lookalike from another script, does not stand for one.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func onlyASCIILettersAreCaseFolded() {
  let group = ["kit", "kite", "able"]
  #expect(EnrollmentFingerprint.matches("KIT Kite ABLE", group))
  #expect("\u{212A}it".lowercased() == "kit")
  #expect(!EnrollmentFingerprint.matches("\u{212A}it kite able", group))
  #expect(!EnrollmentFingerprint.matches("kit kite \u{0430}ble", group))
  #expect(!EnrollmentFingerprint.matches("kit kite a\u{0301}ble", group))
  // Compared by bytes, as hardening: not by Unicode canonical equivalence, under which the Kelvin sign is the
  // letter K.
  #expect("\u{212A}" == "K")
  #expect(!EnrollmentFingerprint.matches("\u{212A}", ["K"]))
}

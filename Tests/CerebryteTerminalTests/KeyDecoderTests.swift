import CerebryteTerminal
import Testing

private let pasteStart = Array("\u{1B}[200~".utf8)
private let pasteEnd = Array("\u{1B}[201~".utf8)

private func keys(_ bytes: [UInt8]) -> [Key] {
  var decoder = KeyDecoder()
  return decoder.feed(bytes)
}

private func keys(_ text: String) -> [Key] {
  keys(Array(text.utf8))
}

private func pasted(_ text: String) -> String? {
  guard case .paste(let result) = keys(pasteStart + Array(text.utf8) + pasteEnd).first else { return nil }
  return result
}

@Test func decodesArrowsAndControl() {
  #expect(keys([0x1B, 0x5B, 0x41, 0x03, 0x0D]) == [.up, .controlC, .enter])
}

@Test func decodesEditingControlBytes() {
  #expect(
    keys([0x01, 0x04, 0x05, 0x0B, 0x15, 0x17, 0x09, 0x7F, 0x08, 0x0A])
      == [
        .controlA, .controlD, .controlE, .controlK, .controlU, .controlW, .tab, .backspace, .backspace,
        .enter,
      ])
  #expect(keys([0x00, 0x02, 0x1F]) == [])
}

@Test func decodesNavigationSequences() {
  #expect(keys("\u{1B}[B\u{1B}[C\u{1B}[D") == [.down, .right, .left])
  #expect(
    keys("\u{1B}OA\u{1B}OB\u{1B}OC\u{1B}OD\u{1B}OH\u{1B}OF") == [.up, .down, .right, .left, .home, .end])
  #expect(keys("\u{1B}[H\u{1B}[1~\u{1B}[7~") == [.home, .home, .home])
  #expect(keys("\u{1B}[F\u{1B}[4~\u{1B}[8~\u{1B}[3~") == [.end, .end, .end, .delete])
}

@Test func decodesWordMovement() {
  #expect(keys("\u{1B}b\u{1B}[1;3D\u{1B}[1;5D") == [.wordLeft, .wordLeft, .wordLeft])
  #expect(keys("\u{1B}f\u{1B}[1;3C\u{1B}[1;5C") == [.wordRight, .wordRight, .wordRight])
}

@Test func optionEnterIsNewline() {
  #expect(keys([0x1B, 0x0D]) == [.newline])
}

@Test func loneEscapeWaitsForFlush() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0x1B]) == [])
  #expect(decoder.flushPendingEscape() == [.escape])
  #expect(decoder.flushPendingEscape() == [])
}

@Test func escapeBeforeAnotherKeyIsKept() {
  #expect(keys([0x1B, 0x03]) == [.escape, .controlC])
  #expect(keys("\u{1B}\u{1B}[A") == [.escape, .up])
}

@Test func flushAbandonsAnUnfinishedSequence() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(Array("\u{1B}[".utf8)) == [])
  #expect(decoder.flushPendingEscape() == [])
  #expect(decoder.feed(Array("a".utf8)) == [.character("a")])
}

@Test func splitSequenceAcrossFeeds() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0x1B]) == [])
  #expect(decoder.feed([0x5B, 0x43]) == [.right])
}

@Test func utf8SplitAcrossFeeds() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0xC3]) == [])
  #expect(decoder.feed([0xA9]) == [.character("é")])
}

@Test func invalidUTF8IsDropped() {
  #expect(keys([0xA9, 0xFF, 0x61]) == [.character("a")])
  #expect(keys([0xE2, 0x61]) == [.character("a")])
  #expect(keys([0xED, 0xA0, 0x80, 0x61]) == [.character("a")])
}

@Test func unknownSequenceIsDropped() {
  #expect(keys("\u{1B}[99~") == [])
  #expect(keys("\u{1B}[201~\u{1B}OZ\u{1B}[1;2C") == [])
  #expect(keys("\u{1B}[" + String(repeating: "1", count: 100) + "~a") == [.character("a")])
}

@Test func controlByteInterruptsASequence() {
  #expect(keys("\u{1B}[1\u{03}") == [.controlC])
}

@Test func bracketedPasteIsOneKey() {
  #expect(keys(pasteStart + Array("ls\n\u{1B}[2J".utf8) + pasteEnd) == [.paste("ls\n\u{1B}[2J")])
}

@Test func pasteKeepsPartialEndMarkers() {
  #expect(pasted("a\u{1B}[20\u{1B}\u{1B}[201x") == "a\u{1B}[20\u{1B}\u{1B}[201x")
}

@Test func pasteSurvivesSplitFeedsAndEscapeFlush() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(pasteStart + Array("ab\u{1B}".utf8)) == [])
  #expect(decoder.flushPendingEscape() == [])
  #expect(decoder.feed(Array("[201~c".utf8)) == [.paste("ab"), .character("c")])
}

@Test func oversizedPasteIsTruncated() {
  let text =
    String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 1) + String(repeating: "é", count: 500_000)
  #expect(pasted(text) == String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 1))
  #expect(pasted(String(repeating: "a", count: 1 << 20))?.utf8.count == KeyDecoder.maximumPasteBytes)
}

@Test func truncationDoesNotSplitAJoinedEmoji() {
  let lead = String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 5)
  #expect(pasted(lead + "👨\u{200D}👩\u{200D}👧") == lead)
}

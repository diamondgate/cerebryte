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

/// The paste that `text` decodes to, or nil unless it decodes to exactly that one key.
private func onlyPaste(_ text: String) -> (text: String, truncated: Bool)? {
  let decoded = keys(pasteStart + Array(text.utf8) + pasteEnd)
  guard decoded.count == 1, case .paste(let result, let truncated) = decoded[0] else { return nil }
  return (result, truncated)
}

private func pasted(_ text: String) -> String? {
  onlyPaste(text)?.text
}

private func truncated(_ text: String) -> Bool? {
  onlyPaste(text)?.truncated
}

@Test(.timeLimit(.minutes(1))) func decodesArrowsAndControl() {
  #expect(keys([0x1B, 0x5B, 0x41, 0x03, 0x0D]) == [.up, .controlC, .enter])
}

@Test(.timeLimit(.minutes(1))) func decodesEditingControlBytes() {
  #expect(
    keys([0x01, 0x04, 0x05, 0x0B, 0x15, 0x17, 0x09, 0x7F, 0x08, 0x0A])
      == [
        .controlA, .controlD, .controlE, .controlK, .controlU, .controlW, .tab, .backspace, .backspace,
        .enter,
      ])
  #expect(keys([0x00, 0x02, 0x1F]) == [])
}

@Test(.timeLimit(.minutes(1))) func decodesControlO() {
  #expect(keys([0x0F]) == [.controlO])
}

@Test(.timeLimit(.minutes(1))) func decodesNavigationSequences() {
  #expect(keys("\u{1B}[B\u{1B}[C\u{1B}[D") == [.down, .right, .left])
  #expect(
    keys("\u{1B}OA\u{1B}OB\u{1B}OC\u{1B}OD\u{1B}OH\u{1B}OF") == [.up, .down, .right, .left, .home, .end])
  #expect(keys("\u{1B}[H\u{1B}[1~\u{1B}[7~") == [.home, .home, .home])
  #expect(keys("\u{1B}[F\u{1B}[4~\u{1B}[8~\u{1B}[3~") == [.end, .end, .end, .delete])
}

@Test(.timeLimit(.minutes(1))) func decodesWordMovement() {
  #expect(keys("\u{1B}b\u{1B}[1;3D\u{1B}[1;5D") == [.wordLeft, .wordLeft, .wordLeft])
  #expect(keys("\u{1B}f\u{1B}[1;3C\u{1B}[1;5C") == [.wordRight, .wordRight, .wordRight])
}

@Test(.timeLimit(.minutes(1))) func optionEnterIsNewline() {
  #expect(keys([0x1B, 0x0D]) == [.newline])
}

@Test(.timeLimit(.minutes(1))) func loneEscapeWaitsForFlush() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0x1B]) == [])
  #expect(decoder.flushPendingEscape() == [.escape])
  #expect(decoder.flushPendingEscape() == [])
}

@Test(.timeLimit(.minutes(1))) func escapeBeforeAnotherKeyIsKept() {
  #expect(keys([0x1B, 0x03]) == [.escape, .controlC])
  #expect(keys("\u{1B}\u{1B}[A") == [.escape, .up])
}

@Test(.timeLimit(.minutes(1))) func flushAbandonsAnUnfinishedSequence() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(Array("\u{1B}[".utf8)) == [])
  #expect(decoder.flushPendingEscape() == [])
  #expect(decoder.feed(Array("a".utf8)) == [.character("a")])
}

@Test(.timeLimit(.minutes(1))) func splitSequenceAcrossFeeds() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0x1B]) == [])
  #expect(decoder.feed([0x5B, 0x43]) == [.right])
}

@Test(.timeLimit(.minutes(1))) func utf8SplitAcrossFeeds() {
  var decoder = KeyDecoder()
  #expect(decoder.feed([0xC3]) == [])
  #expect(decoder.feed([0xA9]) == [.character("é")])
}

@Test(.timeLimit(.minutes(1))) func invalidUTF8IsDropped() {
  #expect(keys([0xA9, 0xFF, 0x61]) == [.character("a")])
  #expect(keys([0xE2, 0x61]) == [.character("a")])
  #expect(keys([0xED, 0xA0, 0x80, 0x61]) == [.character("a")])
}

@Test(.timeLimit(.minutes(1))) func unknownSequenceIsDropped() {
  #expect(keys("\u{1B}[99~") == [])
  #expect(keys("\u{1B}[201~\u{1B}OZ\u{1B}[1;2C") == [])
  #expect(keys("\u{1B}[" + String(repeating: "1", count: 100) + "~a") == [.character("a")])
}

@Test(.timeLimit(.minutes(1))) func controlByteInterruptsASequence() {
  #expect(keys("\u{1B}[1\u{03}") == [.controlC])
}

@Test(.timeLimit(.minutes(1))) func bracketedPasteIsOneKey() {
  #expect(
    keys(pasteStart + Array("ls\n\u{1B}[2J".utf8) + pasteEnd) == [.paste("ls\n\u{1B}[2J", truncated: false)])
}

@Test(.timeLimit(.minutes(1))) func pasteKeepsPartialEndMarkers() {
  #expect(pasted("a\u{1B}[20\u{1B}\u{1B}[201x") == "a\u{1B}[20\u{1B}\u{1B}[201x")
}

@Test(.timeLimit(.minutes(1))) func pasteSurvivesSplitFeeds() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(pasteStart + Array("ab\r".utf8)) == [])
  #expect(decoder.feed(Array("\n\u{1B}".utf8)) == [])
  #expect(decoder.feed(Array("[201~c".utf8)) == [.paste("ab\n", truncated: false), .character("c")])
}

@Test(.timeLimit(.minutes(1))) func pasteNormalizesCarriageReturns() {
  #expect(keys(pasteStart + Array("a\r\nb\rc".utf8) + pasteEnd) == [.paste("a\nb\nc", truncated: false)])
  #expect(pasted("a\r\r\n\nb") == "a\n\n\nb")
}

@Test(.timeLimit(.minutes(1))) func idleFlushLeavesThePasteOpen() {
  var decoder = KeyDecoder()
  #expect(decoder.isPasting == false)
  #expect(decoder.feed(pasteStart + Array("ab".utf8)) == [])
  #expect(decoder.flushPendingEscape() == [])
  #expect(decoder.isPasting == true)
  #expect(decoder.feed(Array("c".utf8) + pasteEnd) == [.paste("abc", truncated: false)])
  #expect(decoder.isPasting == false)
}

@Test(.timeLimit(.minutes(1))) func endUnterminatedPasteEmitsCollectedText() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(pasteStart + Array("abc".utf8)) == [])
  #expect(decoder.endUnterminatedPaste() == [.paste("abc", truncated: false)])
  #expect(decoder.isPasting == false)
  #expect(decoder.feed([0x03]) == [.controlC])
}

@Test(.timeLimit(.minutes(1))) func endUnterminatedPasteKeepsAPartialEndMarker() {
  var decoder = KeyDecoder()
  #expect(decoder.feed(pasteStart + Array("ab\u{1B}[20".utf8)) == [])
  #expect(decoder.endUnterminatedPaste() == [.paste("ab\u{1B}[20", truncated: false)])
}

@Test(.timeLimit(.minutes(1))) func endUnterminatedPasteReportsTruncation() {
  var decoder = KeyDecoder()
  let oversized = String(repeating: "a", count: KeyDecoder.maximumPasteBytes + 1)
  #expect(decoder.feed(pasteStart + Array(oversized.utf8)) == [])
  let expected = String(repeating: "a", count: KeyDecoder.maximumPasteBytes)
  #expect(decoder.endUnterminatedPaste() == [.paste(expected, truncated: true)])
}

@Test(.timeLimit(.minutes(1))) func endUnterminatedPasteEmitsNothingWithoutText() {
  var decoder = KeyDecoder()
  #expect(decoder.endUnterminatedPaste() == [])
  #expect(decoder.feed(pasteStart) == [])
  #expect(decoder.endUnterminatedPaste() == [])
  #expect(decoder.isPasting == false)
  #expect(decoder.feed([0x1B]) == [])
  #expect(decoder.endUnterminatedPaste() == [])
  #expect(decoder.flushPendingEscape() == [.escape])
}

@Test(.timeLimit(.minutes(1))) func oversizedPasteIsTruncated() {
  let text =
    String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 1) + String(repeating: "é", count: 500_000)
  #expect(pasted(text) == String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 1))
  #expect(truncated(text) == true)
  #expect(pasted(String(repeating: "a", count: 1 << 20))?.utf8.count == KeyDecoder.maximumPasteBytes)
  #expect(truncated(String(repeating: "a", count: 1 << 20)) == true)
  #expect(truncated(String(repeating: "a", count: KeyDecoder.maximumPasteBytes)) == false)
}

@Test(.timeLimit(.minutes(1))) func truncationIsJudgedAfterLineBreaksAreNormalized() {
  #expect(truncated(String(repeating: "a\r\n", count: 30_000)) == false)
  #expect(truncated(String(repeating: "a\r\n", count: 40_000)) == true)
}

@Test(.timeLimit(.minutes(1))) func truncationDoesNotSplitAJoinedEmoji() {
  let lead = String(repeating: "a", count: KeyDecoder.maximumPasteBytes - 5)
  #expect(pasted(lead + "👨\u{200D}👩\u{200D}👧") == lead)
  #expect(truncated(lead + "👨\u{200D}👩\u{200D}👧") == true)
}

@Test(.timeLimit(.minutes(1))) func singleShiftHandsBackAByteThatCannotEndIt() {
  #expect(keys("\u{1B}O\u{03}") == [.controlC])
  #expect(keys("\u{1B}O\u{1B}[A") == [.up])
  #expect(keys("\u{1B}Oé") == [.character("é")])
}

@Test(.timeLimit(.minutes(1))) func linuxConsoleFunctionKeyIsDropped() {
  #expect(keys("\u{1B}[[A") == [])
  #expect(keys("\u{1B}[[Ea") == [.character("a")])
  #expect(keys("\u{1B}[[\u{03}") == [.controlC])
  var decoder = KeyDecoder()
  #expect(decoder.feed(Array("\u{1B}[[".utf8)) == [])
  #expect(decoder.flushPendingEscape() == [])
  #expect(decoder.feed(Array("A".utf8)) == [.character("A")])
}

@Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3])
func fourByteCharacterSplitAcrossFeeds(split: Int) {
  let bytes = Array("😀".utf8)
  var decoder = KeyDecoder()
  #expect(decoder.feed(Array(bytes[..<split])) == [])
  #expect(decoder.feed(Array(bytes[split...])) == [.character("😀")])
}

@Test(.timeLimit(.minutes(1))) func pasteEndArrivingInPiecesAfterTheCapGivesOneKey() {
  var decoder = KeyDecoder()
  let oversized = String(repeating: "a", count: KeyDecoder.maximumPasteBytes + 100)
  var decoded = decoder.feed(pasteStart + Array(oversized.utf8))
  for byte in pasteEnd {
    decoded += decoder.feed([byte])
  }
  let expected = String(repeating: "a", count: KeyDecoder.maximumPasteBytes)
  #expect(decoded == [.paste(expected, truncated: true)])
}

@Test(.timeLimit(.minutes(1))) func carriageReturnDoesNotCarryIntoTheNextPaste() {
  let first = pasteStart + Array("a\r".utf8) + pasteEnd
  #expect(
    keys(first + pasteStart + Array("b".utf8) + pasteEnd)
      == [.paste("a\n", truncated: false), .paste("b", truncated: false)])
  #expect(
    keys(first + pasteStart + Array("\nb".utf8) + pasteEnd)
      == [.paste("a\n", truncated: false), .paste("\nb", truncated: false)])
}

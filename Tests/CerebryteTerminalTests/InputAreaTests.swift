import CerebryteTerminal
import Testing

private func editor(_ text: String, cursor: Int? = nil) -> LineEditor {
  var editor = LineEditor()
  _ = editor.apply(.paste(text, truncated: false))
  for _ in 0..<(editor.cursor - (cursor ?? editor.cursor)) { _ = editor.apply(.left) }
  return editor
}

private func drawn(
  _ text: String, cursor: Int? = nil, status: String? = nil, width: Int = 80, height: Int = 24
) -> String {
  var area = InputArea()
  return area.redraw(editor: editor(text, cursor: cursor), status: status, width: width, height: height)
}

private let fortyLines = (1...40).map { "line \($0)" }.joined(separator: "\n")

/// The rows of a first draw, without the escape sequences around them.
private func rows(of output: String) -> [Substring] {
  var rows = output.dropFirst("\r\u{1B}[J".count).split(separator: "\r\n")
  if let last = rows.indices.last { rows[last] = rows[last].prefix { $0 != "\u{1B}" && $0 != "\r" } }
  return rows
}

@Test(.timeLimit(.minutes(1))) func firstDrawHasNoCursorUp() {
  #expect(drawn("abc") == "\r\u{1B}[J❯ abc\r\u{1B}[5C")
}

@Test(.timeLimit(.minutes(1))) func secondDrawErasesPreviousRows() {
  var area = InputArea()
  _ = area.redraw(editor: editor("one\ntwo\nthree"), status: nil, width: 80, height: 24)

  let output = area.redraw(editor: editor("x"), status: nil, width: 80, height: 24)

  #expect(output.hasPrefix("\r\u{1B}[2A\u{1B}[J"))
}

@Test(.timeLimit(.minutes(1))) func cursorPlacedAtEditorCursor() {
  #expect(drawn("abc", cursor: 1).hasSuffix("\r\u{1B}[3C"))
}

@Test(.timeLimit(.minutes(1))) func statusIsDimmedBeneathAndTheCursorReturnsAboveIt() {
  #expect(drawn("abc", status: "ready") == "\r\u{1B}[J❯ abc\r\n  \u{1B}[2mready\u{1B}[0m\u{1B}[1A\r\u{1B}[5C")
}

@Test(.timeLimit(.minutes(1))) func statusIsSanitized() {
  let output = drawn("", status: "a\u{1B}[2Jb\nc")

  #expect(output.contains("a?[2Jb?c"))
  #expect(!output.contains("\u{1B}[2J"))
}

@Test(.timeLimit(.minutes(1))) func longStatusIsCutToOneRow() {
  #expect(drawn("", status: "abcdefghij", width: 6).contains("\r\n  \u{1B}[2mabc…\u{1B}[0m"))
}

@Test(.timeLimit(.minutes(1))) func pastedEscapeBytesAreShownAsText() {
  #expect(drawn("a\u{1B}[2J").contains("❯ a?[2J"))
}

@Test(.timeLimit(.minutes(1))) func longInputWrapsWithContinuationRowsIndented() {
  #expect(drawn("hello world", width: 10) == "\r\u{1B}[J❯ hello\r\n  world\r\u{1B}[7C")
}

@Test(.timeLimit(.minutes(1))) func cursorOnAnEarlierRowMovesUpToIt() {
  #expect(drawn("hello world", cursor: 2, width: 10).hasSuffix("  world\u{1B}[1A\r\u{1B}[4C"))
}

@Test(.timeLimit(.minutes(1))) func cursorAfterTheSpaceAtABreakStartsTheNextRow() {
  #expect(drawn("hello world", cursor: 6, width: 10).hasSuffix("  world\r\u{1B}[2C"))
}

@Test(.timeLimit(.minutes(1)), arguments: ["abcdefgh", "abcdefgh ", "abcdefgh   "])
func cursorPastTheLastColumnGetsARowOfItsOwn(text: String) {
  #expect(drawn(text, width: 10) == "\r\u{1B}[J❯ abcdefgh\r\n  \r\u{1B}[2C")
}

@Test(.timeLimit(.minutes(1))) func cursorOnAnEmptyLineIsOnThatRow() {
  #expect(drawn("a\n\nb", cursor: 2) == "\r\u{1B}[J❯ a\r\n  \r\n  b\u{1B}[1A\r\u{1B}[2C")
}

@Test(.timeLimit(.minutes(1))) func cursorColumnCountsWideCharactersTwice() {
  #expect(drawn("日本語", cursor: 2).hasSuffix("\r\u{1B}[6C"))
}

@Test(.timeLimit(.minutes(1)), arguments: 0...10)
func narrowWidthsDrawEveryCharacter(width: Int) {
  let output = drawn("ab 日本 👨‍👩‍👧 e\u{301}", status: "ready", width: width)

  for character in ["a", "b", "日", "本", "👨‍👩‍👧", "e\u{301}"] {
    #expect(output.contains(character))
  }
}

@Test(.timeLimit(.minutes(1))) func clearErasesTheAreaAndForgetsIt() {
  var area = InputArea()
  _ = area.redraw(editor: editor("one\ntwo"), status: "ready", width: 80, height: 24)

  #expect(area.clear() == "\r\u{1B}[1A\u{1B}[J")
  #expect(area.clear() == "\r\u{1B}[J")
}

@Test(.timeLimit(.minutes(1))) func printAboveClearsPrintsAndRedraws() {
  var area = InputArea()
  _ = area.redraw(editor: editor("one\ntwo"), status: nil, width: 80, height: 24)

  let output = area.printAbove("! note\n", editor: editor("x"), status: nil, width: 80, height: 24)

  #expect(output == "\r\u{1B}[1A\u{1B}[J! note\n\r\u{1B}[J❯ x\r\u{1B}[3C")
}

@Test(.timeLimit(.minutes(1))) func tallInputIsWindowedAroundCursor() {
  let rows = rows(of: drawn(fortyLines, height: 10))

  #expect(
    rows == [
      "  …", "  line 34", "  line 35", "  line 36", "  line 37", "  line 38", "  line 39", "  line 40",
    ])
}

@Test(.timeLimit(.minutes(1))) func windowFollowsCursorUp() {
  let output = drawn(fortyLines, cursor: 0, height: 10)

  #expect(rows(of: output).count == 8)
  #expect(rows(of: output).first == "❯ line 1")
  #expect(!output.contains("…"))
  #expect(output.hasSuffix("\u{1B}[7A\r\u{1B}[2C"))
}

@Test(.timeLimit(.minutes(1))) func windowedDrawRemembersOnlyTheRowsDrawn() {
  var area = InputArea()
  let output = area.redraw(editor: editor(fortyLines), status: "ready", width: 80, height: 10)

  #expect(output.contains("line 40\r\n  \u{1B}[2mready\u{1B}[0m\u{1B}[1A"))
  #expect(area.clear() == "\r\u{1B}[7A\u{1B}[J")
}

@Test(.timeLimit(.minutes(1)), arguments: 0...3)
func shortTerminalStillShowsTheCursorRow(height: Int) {
  #expect(rows(of: drawn(fortyLines, height: height)) == ["  line 40"])
}

@Test(.timeLimit(.minutes(1))) func forgetDrawnRowsMakesNextDrawFresh() {
  var area = InputArea()
  _ = area.redraw(editor: editor("one\ntwo"), status: nil, width: 80, height: 24)

  area.forgetDrawnRows()

  #expect(area.redraw(editor: editor("x"), status: nil, width: 80, height: 24) == "\r\u{1B}[J❯ x\r\u{1B}[3C")
}

import CerebryteTerminal
import Testing

extension LineEditor {
  fileprivate mutating func type(_ text: String) {
    for scalar in text.unicodeScalars { _ = apply(.character(Character(scalar))) }
  }
}

@Test(.timeLimit(.minutes(1))) func typingAndSubmit() {
  var editor = LineEditor()
  editor.type("hi")
  #expect(editor.apply(.enter) == .submit("hi"))
  #expect(editor.text.isEmpty)
  #expect(editor.cursor == 0)
  #expect(editor.apply(.enter) == .none)
}

@Test(.timeLimit(.minutes(1))) func newlineInsertsLineBreak() {
  var editor = LineEditor()
  editor.type("a")
  #expect(editor.apply(.newline) == .none)
  editor.type("b")
  #expect(editor.text == "a\nb")
}

@Test(.timeLimit(.minutes(1))) func escapeInterruptsAndKeepsText() {
  var editor = LineEditor()
  editor.type("a")
  #expect(editor.apply(.escape) == .interrupt)
  #expect(editor.text == "a")
}

@Test(.timeLimit(.minutes(1))) func controlCTwiceOnEmptyQuits() {
  var editor = LineEditor()
  #expect(editor.apply(.controlC) == .none)
  #expect(editor.apply(.controlC) == .quit)
}

@Test(.timeLimit(.minutes(1))) func controlCOnEmptyNeedsToBeConsecutive() {
  var editor = LineEditor()
  _ = editor.apply(.controlC)
  _ = editor.apply(.left)
  #expect(editor.apply(.controlC) == .none)
}

@Test(.timeLimit(.minutes(1))) func controlCClearsNonEmpty() {
  var editor = LineEditor()
  editor.type("abc")
  #expect(editor.apply(.controlC) == .cleared)
  #expect(editor.text.isEmpty)
  #expect(editor.cursor == 0)
}

@Test(.timeLimit(.minutes(1))) func controlDQuitsOnlyWhenEmptyAndOtherwiseDeletesForward() {
  var editor = LineEditor()
  editor.type("ab")
  _ = editor.apply(.home)
  #expect(editor.apply(.controlD) == .none)
  #expect(editor.text == "b")
  _ = editor.apply(.controlD)
  #expect(editor.apply(.controlD) == .quit)
}

@Test(.timeLimit(.minutes(1))) func historyUpRecallsLast() {
  var editor = LineEditor(history: ["one", "two"])
  #expect(editor.apply(.up) == .historyChanged)
  #expect(editor.text == "two")
  #expect(editor.cursor == 3)
}

@Test(.timeLimit(.minutes(1))) func historyWalksBothWaysAndReturnsToTheDraft() {
  var editor = LineEditor(history: ["one"])
  editor.type("draft")
  _ = editor.apply(.up)
  #expect(editor.apply(.up) == .none)
  #expect(editor.text == "one")
  #expect(editor.apply(.down) == .historyChanged)
  #expect(editor.text == "draft")
  #expect(editor.apply(.down) == .none)
}

@Test(.timeLimit(.minutes(1))) func submittedTextJoinsHistory() {
  var editor = LineEditor()
  editor.type("hi")
  _ = editor.apply(.enter)
  _ = editor.apply(.up)
  #expect(editor.text == "hi")
}

@Test(.timeLimit(.minutes(1))) func recalledHistoryIsSanitized() {
  var editor = LineEditor(history: ["a\u{1B}b"])
  _ = editor.apply(.up)
  #expect(editor.text == "a?b")
}

@Test(.timeLimit(.minutes(1))) func typedScalarsMergeIntoGraphemes() {
  var editor = LineEditor()
  editor.type("e\u{301}")
  #expect(editor.cursor == 1)
  editor.type("👨\u{200D}👩")
  #expect(editor.cursor == 2)
  _ = editor.apply(.backspace)
  #expect(editor.text == "e\u{301}")
  _ = editor.apply(.backspace)
  #expect(editor.text.isEmpty)
}

@Test(.timeLimit(.minutes(1))) func cursorStaysAfterAGraphemeThatJoinsWhatFollows() {
  var editor = LineEditor()
  editor.type("👨👩")
  _ = editor.apply(.left)
  editor.type("\u{200D}")
  #expect(editor.cursor == 1)
  #expect(editor.text.count == 1)
}

@Test(.timeLimit(.minutes(1))) func cursorMovesAndEditsByGrapheme() {
  var editor = LineEditor()
  editor.type("a日c")
  _ = editor.apply(.left)
  _ = editor.apply(.left)
  #expect(editor.cursor == 1)
  _ = editor.apply(.delete)
  #expect(editor.text == "ac")
  _ = editor.apply(.right)
  #expect(editor.cursor == 2)
  _ = editor.apply(.right)
  #expect(editor.cursor == 2)
}

@Test(.timeLimit(.minutes(1))) func wordAndLineKeys() {
  var editor = LineEditor()
  _ = editor.apply(.paste("one two\nthree four", truncated: false))
  _ = editor.apply(.wordLeft)
  #expect(editor.cursor == 14)
  _ = editor.apply(.controlW)
  #expect(editor.text == "one two\nfour")
  _ = editor.apply(.controlA)
  #expect(editor.cursor == 8)
  _ = editor.apply(.wordRight)
  #expect(editor.cursor == 12)
  _ = editor.apply(.controlU)
  #expect(editor.text == "one two\n")
  _ = editor.apply(.up)
  _ = editor.apply(.controlC)
  editor.type("ab")
  _ = editor.apply(.newline)
  editor.type("cd")
  for _ in 0..<4 { _ = editor.apply(.left) }
  _ = editor.apply(.controlK)
  #expect(editor.text == "a\ncd")
  _ = editor.apply(.controlE)
  #expect(editor.cursor == 1)
}

@Test(.timeLimit(.minutes(1))) func pasteBecomesPlainText() {
  var editor = LineEditor()
  _ = editor.apply(.paste("ls\n\t\u{1B}[2J", truncated: false))
  #expect(editor.text == "ls\n    ?[2J")
}

@Test(.timeLimit(.minutes(1))) func truncatedPasteIsRefused() {
  var editor = LineEditor()
  editor.type("ab")
  _ = editor.apply(.left)
  #expect(editor.apply(.paste("cut short", truncated: true)) == .refused)
  #expect(editor.text == "ab")
  #expect(editor.cursor == 1)
}

@Test(.timeLimit(.minutes(1))) func inputCapStopsInsertion() {
  var editor = LineEditor()
  editor.type("ab")
  let tooLong = String(repeating: "x", count: LineEditor.maximumInputBytes - 1)
  #expect(editor.apply(.paste(tooLong, truncated: false)) == .refused)
  #expect(editor.text == "ab")
  #expect(editor.apply(.paste(String(tooLong.dropLast()), truncated: false)) == .none)
  #expect(editor.text.utf8.count == LineEditor.maximumInputBytes)
  #expect(editor.apply(.character("y")) == .refused)
  #expect(editor.apply(.newline) == .refused)
  #expect(editor.text.utf8.count == LineEditor.maximumInputBytes)
}

@Test(.timeLimit(.minutes(1))) func controlOLeavesTheTextAlone() {
  var editor = LineEditor()
  editor.type("ab")
  #expect(editor.apply(.controlO) == .none)
  #expect(editor.text == "ab")
  #expect(editor.cursor == 2)
}

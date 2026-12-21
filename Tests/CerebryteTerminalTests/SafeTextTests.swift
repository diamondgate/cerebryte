import CerebryteTerminal
import Testing

@Test func printableReplacesEscapeAndBidi() {
  #expect(SafeText.printable("a\u{1B}[2Jb\u{202E}c\nd") == "a?[2Jb?c?d")
}

@Test func displayableKeepsNewlinesAndExpandsTabs() {
  #expect(SafeText.displayable("a\n\tb\u{1B}") == "a\n    b?")
}

@Test func unassignedScalarIsReplaced() {
  #expect(SafeText.printable("a\u{0378}b") == "a?b")
}

@Test func displayableKeepsZeroWidthJoiner() {
  #expect(SafeText.displayable("👨\u{200D}👩") == "👨\u{200D}👩")
  #expect(SafeText.displayable("a\u{202E}b") == "a?b")
}

@Test func displayableNormalizesCRLF() {
  #expect(SafeText.displayable("a\r\nb\rc") == "a\nb?c")
}

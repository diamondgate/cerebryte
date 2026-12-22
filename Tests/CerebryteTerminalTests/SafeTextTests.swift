import CerebryteTerminal
import Testing

@Test(.timeLimit(.minutes(1))) func printableReplacesEscapeAndBidi() {
  #expect(SafeText.printable("a\u{1B}[2Jb\u{202E}c\nd") == "a?[2Jb?c?d")
}

@Test(.timeLimit(.minutes(1))) func displayableKeepsNewlinesAndExpandsTabs() {
  #expect(SafeText.displayable("a\n\tb\u{1B}") == "a\n    b?")
}

@Test(.timeLimit(.minutes(1))) func unassignedScalarIsReplaced() {
  #expect(SafeText.printable("a\u{0378}b") == "a?b")
}

@Test(.timeLimit(.minutes(1))) func displayableKeepsZeroWidthJoiner() {
  #expect(SafeText.displayable("👨\u{200D}👩") == "👨\u{200D}👩")
  #expect(SafeText.displayable("a\u{202E}b") == "a?b")
}

@Test(.timeLimit(.minutes(1))) func displayableNormalizesCRLF() {
  #expect(SafeText.displayable("a\r\nb\rc") == "a\nb?c")
}

@Test(.timeLimit(.minutes(1)), arguments: ["\u{7F}", "\u{9B}", "\u{2028}", "\u{2029}"])
func deleteControlSequenceIntroducerAndSeparatorsAreReplaced(character: String) {
  #expect(SafeText.printable("a\(character)b") == "a?b")
  #expect(SafeText.displayable("a\(character)b") == "a?b")
}

@Test(.timeLimit(.minutes(1))) func isUnsafeMatchesPrintable() {
  // Printable, control, format, separator, unassigned and supplementary-plane scalars; no literal "?".
  let sample: [Unicode.Scalar] = [
    "a", " ", "é", "👨", "\u{0}", "\t", "\n", "\r", "\u{1B}", "\u{7F}", "\u{9B}", "\u{AD}", "\u{200D}",
    "\u{202E}", "\u{2028}", "\u{2029}", "\u{FEFF}", "\u{0378}", "\u{E0041}",
  ]
  for scalar in sample {
    #expect(SafeText.isUnsafe(scalar) == (SafeText.printable(String(scalar)) == "?"), "\(scalar.value)")
  }
}

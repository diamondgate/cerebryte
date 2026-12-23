import CerebryteTerminal
import Testing

private let escape = "\u{1B}"

/// Text that tries to drive the terminal, reorder what is read or break a layout.
private let hostileTexts: [String] =
  [
    // C0, DEL and C1.
    String(String.UnicodeScalarView((0x00...0x1F).compactMap(Unicode.Scalar.init))),
    "a\u{7F}b",
    String(String.UnicodeScalarView((0x80...0x9F).compactMap(Unicode.Scalar.init))),
    "\u{9B}2J",
    // OSC, DCS, a reset, auto-wrap on and styles the renderer does not use.
    "\(escape)]0;title\u{07}", "\(escape)Pq\(escape)\\", "\(escape)c", "\(escape)[?7h", "\(escape)[2J",
    "\(escape)[31m\(escape)[8m",
    // Bidirectional overrides and isolates.
    "a\u{202A}b\u{202B}c\u{202C}d\u{202D}e\u{202E}f", "a\u{2066}b\u{2067}c\u{2068}d\u{2069}e",
    // Line and paragraph separators, byte order mark, soft hyphen.
    "a\u{2028}b\u{2029}c", "\u{FEFF}a", "a\u{AD}b",
    "e" + String(repeating: "\u{301}", count: 200),
    "\u{301}starts with a mark\n\u{301}and so does this line",
    "╭───╮\n│ approve? │\r\n╰───╯",
  ] + [String(repeating: "日", count: 500)]

/// Every width narrow enough to cut a marker, a frame or an escape, and two that text fits in. Few, because
/// these tests hold a core for as long as they run, and the suites beside them wait on fixed limits.
private let widths = Array(1...12) + [20, 40]

/// The scalars `SafeText` would not let through.
private func unsafeScalars(in text: String) -> [Unicode.Scalar] {
  // Each scalar is asked about once, since the long texts repeat a few many times over.
  Set(text.unicodeScalars).filter { SafeText.printable(String($0)) != String($0) }
}

private func rows(of output: String) -> [Substring.UnicodeScalarView] {
  output.unicodeScalars.split(separator: "\n").map { Substring.UnicodeScalarView($0) }
}

private func starts(_ row: Substring.UnicodeScalarView, withAnyOf markers: [String]) -> Bool {
  markers.contains { row.starts(with: $0.unicodeScalars) }
}

/// By scalar, as a terminal reads: a combining mark after a sequence is not part of it.
private func replacing(_ sequence: String, with replacement: String, in text: String) -> String {
  let scalars = text.unicodeScalars.replacing(
    Array(sequence.unicodeScalars), with: Array(replacement.unicodeScalars))
  return String(String.UnicodeScalarView(scalars))
}

private func removing(_ sequences: [String], from text: String) -> String {
  sequences.reduce(text) { replacing(escape + $1, with: "", in: $0) }
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true])
func hostileTextCannotDriveTheTerminalThroughABlock(color: Bool) {
  for width in widths {
    let renderer = Renderer(width: width, color: color)
    let styles = color ? ["[0m", "[1m", "[2m", "[7m"] : []
    for text in hostileTexts {
      let blocks: [(Block, [String])] = [
        (.operatorMessage(text), ["> "]),
        (.assistantText(text), ["⏺ ", "  "]),
        (.assistantText("```\n\(text)\n```"), ["⏺ ", "  "]),
        (.assistantText("**\(text)** `\(text)`"), ["⏺ ", "  "]),
        (.toolCall(text), ["● "]),
        (.toolCall(text, outcome: text), ["● ", "  "]),
        (.notice(text), ["! "]),
        (
          .approval(
            ApprovalCard(title: text, fields: [ApprovalField(label: text, value: text)], choices: [text])),
          ["╭", "│", "╰"]
        ),
      ]
      for (block, markers) in blocks {
        let output = removing(styles, from: renderer.render(block))
        let leaked = unsafeScalars(in: output.replacing("\n", with: ""))
        #expect(leaked.isEmpty, "width \(width): \(leaked.map(\.value))")
        #expect(rows(of: output).allSatisfy { starts($0, withAnyOf: markers) }, "width \(width)")
      }
    }
  }
}

@Test(.timeLimit(.minutes(1)))
func hostileTextCannotDriveTheTerminalThroughTheInputArea() {
  for text in hostileTexts {
    var editor = LineEditor()
    _ = editor.apply(.paste(text, truncated: false))
    for width in widths {
      var area = InputArea()
      // With a small height, so that long input is windowed.
      let output = area.redraw(editor: editor, status: text, width: width, height: 8)
      // The area's own output: line ends, returns before its sequences, erase, cursor movement and the dim status.
      let moves = (1...64).flatMap { ["[\($0)A", "[\($0)C"] }
      let returned = replacing("\r" + escape, with: escape, in: replacing("\r\n", with: "\n", in: output))
      let shown = removing(["[J", "[2m", "[0m"] + moves, from: returned)
      // Zero-width joiners stay in typed text, to keep emoji whole.
      let leaked = unsafeScalars(in: shown.replacing("\n", with: "")).filter { $0 != "\u{200D}" }
      #expect(leaked.isEmpty, "width \(width): \(leaked.map(\.value))")
      #expect(rows(of: shown).allSatisfy { starts($0, withAnyOf: ["❯ ", "  "]) }, "width \(width)")
    }
  }
}

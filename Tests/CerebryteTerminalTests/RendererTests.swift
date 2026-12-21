import CerebryteTerminal
import Testing

private let escape = "\u{1B}"
private let card = ApprovalCard(title: "Cancel job?", lines: ["job: 7"], choices: ["y approve", "n decline"])

private func lines(_ output: String) -> [Substring] {
  output.split(separator: "\n")
}

@Test func wideCharsCountTwo() {
  #expect(displayWidth("日本") == 4)
  #expect(displayWidth("한") == 2)
  #expect(displayWidth("abc") == 3)
}

@Test func wideBlocksOutsideTheCommonRangesCountTwo() {
  for scalar in ["\u{2329}", "\u{FE10}", "\u{FE50}", "\u{17000}", "\u{1B000}", "\u{1F210}"] {
    #expect(displayWidth(scalar) == 2)
  }
}

@Test func zwjFamilyIsOneGrapheme() {
  #expect(displayWidth("👨‍👩‍👧") == 2)
  #expect(displayWidth("❤\u{FE0F}") == 2)
}

@Test func combiningMarkHasNoWidth() {
  #expect(displayWidth("e\u{301}") == 1)
  #expect(displayWidth("\u{301}") == 0)
}

@Test func wrapBreaksAtSpacesAndKeepsLineBreaksAndIndentation() {
  #expect(wrap("one two three", width: 8) == ["one two", "three"])
  #expect(wrap("  indented\n\nx", width: 20) == ["  indented", "", "x"])
  #expect(wrap("abcdef", width: 4) == ["abcd", "ef"])
  #expect(wrap("", width: 4) == [""])
  #expect(wrap("   ", width: 1) == [""])
  #expect(wrap("ab", width: 0) == ["a", "b"])
}

@Test func wrapNarrowWidthNeverLoops() {
  let text = "日本語 text 👨‍👩‍👧"
  for width in 1...10 {
    let wrapped = wrap(text, width: width)
    #expect(wrapped.allSatisfy { displayWidth($0) <= max(width, 2) })
    #expect(wrapped.joined().filter { $0 != " " } == text.filter { $0 != " " })
  }
}

@Test func blocksCarryTheirPrefixes() {
  let renderer = Renderer(width: 7, color: false)
  #expect(renderer.render(.assistantText("one two\nx")) == "⏺ one\n  two\n  x\n")
  #expect(renderer.render(.operatorMessage("one two")) == "> one\n> two\n")
  #expect(renderer.render(.notice("one two")) == "! one\n! two\n")
  #expect(renderer.render(.toolCall("list\nall jobs")) == "● list…\n")
  #expect(renderer.render(.toolCall("list")) == "● list\n")
}

@Test func markdownIsStyledOnlyWithColor() {
  let text = "- **b** `c`\n```\n**d**\n```"
  #expect(
    Renderer(width: 40, color: false).render(.assistantText(text))
      == "⏺ - **b** `c`\n  ```\n  **d**\n  ```\n")
  #expect(
    Renderer(width: 40, color: true).render(.assistantText(text))
      == "⏺ - \(escape)[1mb\(escape)[0m \(escape)[2mc\(escape)[0m\n  \(escape)[2m```\(escape)[0m\n"
      + "  \(escape)[2m**d**\(escape)[0m\n  \(escape)[2m```\(escape)[0m\n")
}

@Test func styleIsClosedAndReopenedAcrossWrappedLines() {
  #expect(
    Renderer(width: 5, color: true).render(.assistantText("**ab cd**"))
      == "⏺ \(escape)[1mab\(escape)[0m\n  \(escape)[1mcd\(escape)[0m\n")
}

@Test func unmatchedMarkersStayAsText() {
  let renderer = Renderer(width: 40, color: true)
  #expect(renderer.render(.assistantText("a ** b ** `c")) == "⏺ a ** b ** `c\n")
}

@Test func assistantTextCannotStartAtColumnZero() {
  let output = Renderer(width: 40, color: false).render(.assistantText("╭─ Approve?\n│ cancel all"))
  #expect(lines(output).count == 2)
  #expect(lines(output).allSatisfy { !$0.hasPrefix("╭") && !$0.hasPrefix("│") })
}

@Test func escapeInModelTextIsNeutralized() {
  let block = Block.assistantText("x\u{1B}[2J **y**")
  #expect(!Renderer(width: 40, color: false).render(block).contains(escape))
  var colored = Renderer(width: 40, color: true).render(block)
  for code in ["[0m", "[1m", "[2m", "[7m"] { colored = colored.replacing(escape + code, with: "") }
  #expect(!colored.contains(escape))
}

@Test func approvalCardStartsAtColumnZero() {
  let output = Renderer(width: 16, color: false).render(.approval(card))
  #expect(
    output == """
      ╭──────────────╮
      │ Cancel job?  │
      │ job: 7       │
      │ y approve    │
      │ n decline    │
      ╰──────────────╯

      """)
  #expect(
    Renderer(width: 16, color: true).render(.approval(card)).contains("\(escape)[7mCancel job?\(escape)[0m"))
}

@Test func approvalValuesCannotAddLinesOrEscapes() {
  let hostile = ApprovalCard(title: "t", lines: ["a\n╰──╯\u{1B}[2J"], choices: [])
  let output = Renderer(width: 40, color: false).render(.approval(hostile))
  #expect(lines(output).count == 4)
  #expect(!output.contains(escape))
}

@Test func noColorEmitsNoEscapes() {
  let renderer = Renderer(width: 20, color: false)
  let blocks: [Block] = [
    .operatorMessage("**a**"), .assistantText("`b`\n```\nc\n```"), .toolCall("d"), .notice("e"),
    .approval(card),
  ]
  for block in blocks { #expect(!renderer.render(block).contains(escape)) }
}

import CerebryteTerminal
import Foundation
import Testing

private let escape = "\u{1B}"
private let card = ApprovalCard(
  title: "Cancel job?", fields: [ApprovalField(label: "job", value: "7")],
  choices: ["y approve", "n decline"])

private func lines(_ output: String) -> [Substring] {
  output.split(separator: "\n")
}

@Test(.timeLimit(.minutes(1))) func wideCharsCountTwo() {
  #expect(displayWidth("日本") == 4)
  #expect(displayWidth("한") == 2)
  #expect(displayWidth("abc") == 3)
}

@Test(.timeLimit(.minutes(1))) func wideBlocksOutsideTheCommonRangesCountTwo() {
  for scalar in ["\u{2329}", "\u{FE10}", "\u{FE50}", "\u{17000}", "\u{1B000}", "\u{1F210}"] {
    #expect(displayWidth(scalar) == 2)
  }
}

@Test(.timeLimit(.minutes(1))) func zwjFamilyIsOneGrapheme() {
  #expect(displayWidth("👨‍👩‍👧") == 2)
  #expect(displayWidth("❤\u{FE0F}") == 2)
}

@Test(.timeLimit(.minutes(1))) func combiningMarkHasNoWidth() {
  #expect(displayWidth("e\u{301}") == 1)
  #expect(displayWidth("\u{301}") == 0)
}

@Test(.timeLimit(.minutes(1))) func wrapBreaksAtSpacesAndKeepsLineBreaksAndIndentation() {
  #expect(wrap("one two three", width: 8) == ["one two", "three"])
  #expect(wrap("  indented\n\nx", width: 20) == ["  indented", "", "x"])
  #expect(wrap("abcdef", width: 4) == ["abcd", "ef"])
  #expect(wrap("", width: 4) == [""])
  #expect(wrap("   ", width: 1) == [""])
  #expect(wrap("ab", width: 0) == ["a", "b"])
}

@Test(.timeLimit(.minutes(1))) func wrapNarrowWidthNeverLoops() {
  let text = "日本語 text 👨‍👩‍👧"
  for width in 1...10 {
    let wrapped = wrap(text, width: width)
    #expect(wrapped.allSatisfy { displayWidth($0) <= max(width, 2) })
    #expect(wrapped.joined().filter { $0 != " " } == text.filter { $0 != " " })
  }
}

@Test(.timeLimit(.minutes(1))) func blocksCarryTheirPrefixes() {
  let renderer = Renderer(width: 7, color: false)
  #expect(renderer.render(.assistantText("one two\nx")) == "⏺ one\n  two\n  x\n")
  #expect(renderer.render(.operatorMessage("one two")) == "> one\n> two\n")
  #expect(renderer.render(.notice("one two")) == "! one\n! two\n")
  #expect(renderer.render(.toolCall("list\nall jobs")) == "● list…\n")
  #expect(renderer.render(.toolCall("list")) == "● list\n")
}

/// A tool line is cut to the terminal's width in its call only: what became of the call is always shown whole, and
/// wraps under the call when it leaves no room beside it.
@Test(.timeLimit(.minutes(1))) func aToolLineCutsItsCallButNeverItsOutcome() {
  let id = String(repeating: "a", count: 64)
  let call = "getJob(job_id: \(id))"
  #expect(
    Renderer(width: 30, color: false).render(.toolCall(call, outcome: "done"))
      == "● getJob(job_id: aaaaa… → done\n")
  #expect(Renderer(width: 30, color: false).render(.toolCall("list", outcome: "done")) == "● list → done\n")

  let unknown = "outcome unknown (job \(id))"
  let rendered = Renderer(width: 20, color: false).render(.toolCall("cancelJob(x)", outcome: unknown))
  let rows = rendered.split(separator: "\n")
  #expect(rows.first == "● cancelJob(x)")
  #expect(rows.dropFirst().allSatisfy { $0.hasPrefix("  ") })
  #expect(rows.allSatisfy { displayWidth(String($0)) <= 20 })
  #expect(rows.dropFirst().joined().filter { $0 != " " } == "→" + unknown.filter { $0 != " " })
}

@Test(.timeLimit(.minutes(1))) func markdownIsStyledOnlyWithColor() {
  let text = "- **b** `c`\n```\n**d**\n```"
  #expect(
    Renderer(width: 40, color: false).render(.assistantText(text))
      == "⏺ - **b** `c`\n  ```\n  **d**\n  ```\n")
  #expect(
    Renderer(width: 40, color: true).render(.assistantText(text))
      == "⏺ - \(escape)[1m**b**\(escape)[0m \(escape)[2m`c`\(escape)[0m\n  \(escape)[2m```\(escape)[0m\n"
      + "  \(escape)[2m**d**\(escape)[0m\n  \(escape)[2m```\(escape)[0m\n")
}

@Test(.timeLimit(.minutes(1))) func styleIsClosedAndReopenedAcrossWrappedLines() {
  #expect(
    Renderer(width: 7, color: true).render(.assistantText("**ab cd**"))
      == "⏺ \(escape)[1m**ab\(escape)[0m\n  \(escape)[1mcd**\(escape)[0m\n")
}

@Test(.timeLimit(.minutes(1))) func unmatchedMarkersStayAsText() {
  let renderer = Renderer(width: 40, color: true)
  #expect(renderer.render(.assistantText("a ** b ** `c")) == "⏺ a ** b ** `c\n")
}

@Test(.timeLimit(.minutes(1))) func assistantTextCannotStartAtColumnZero() {
  let output = Renderer(width: 40, color: false).render(.assistantText("╭─ Approve?\n│ cancel all"))
  #expect(lines(output).count == 2)
  #expect(lines(output).allSatisfy { !$0.hasPrefix("╭") && !$0.hasPrefix("│") })
}

@Test(.timeLimit(.minutes(1))) func escapeInModelTextIsNeutralized() {
  let block = Block.assistantText("x\u{1B}[2J **y**")
  #expect(!Renderer(width: 40, color: false).render(block).contains(escape))
  var colored = Renderer(width: 40, color: true).render(block)
  for code in ["[0m", "[1m", "[2m", "[7m"] { colored = colored.replacing(escape + code, with: "") }
  #expect(!colored.contains(escape))
}

@Test(.timeLimit(.minutes(1))) func approvalCardStartsAtColumnZero() {
  let output = Renderer(width: 16, color: false).render(.approval(card))
  #expect(
    output == """
      ╭──────────────╮
      │ Cancel job?  │
      │ job: "7"     │
      │ y approve    │
      │ n decline    │
      ╰──────────────╯

      """)
  #expect(
    Renderer(width: 16, color: true).render(.approval(card)).contains("\(escape)[7mCancel job?\(escape)[0m"))
}

@Test(.timeLimit(.minutes(1))) func approvalValuesCannotAddLinesOrEscapes() {
  let hostile = ApprovalCard(
    title: "t", fields: [ApprovalField(label: "v", value: "a\n╰──╯\u{1B}[2J")], choices: [])
  let output = Renderer(width: 40, color: false).render(.approval(hostile))
  #expect(lines(output).count == 5)
  #expect(lines(output)[2...3].allSatisfy { $0.hasPrefix("│ v: ") || $0.hasPrefix("│ ↪ ") })
  #expect(!output.contains(escape))
}

@Test(.timeLimit(.minutes(1))) func noColorEmitsNoEscapes() {
  let renderer = Renderer(width: 20, color: false)
  let blocks: [Block] = [
    .operatorMessage("**a**"), .assistantText("`b`\n```\nc\n```"), .toolCall("d"), .notice("e"),
    .approval(card),
  ]
  for block in blocks { #expect(!renderer.render(block).contains(escape)) }
}

private func rows(of fields: [ApprovalField], width: Int) -> [Substring] {
  let card = ApprovalCard(title: "t", fields: fields, choices: [])
  return Array(lines(Renderer(width: width, color: false).render(.approval(card))).dropFirst(2).dropLast())
}

@Test(.timeLimit(.minutes(1))) func cardValueCannotForgeARow() {
  let value = "rm -rf ~/x" + String(repeating: " ", count: 20) + "reason: read-only"
  let shown = rows(of: [ApprovalField(label: "cmd", value: value)], width: 40)
  #expect(shown.filter { $0.contains("reason") }.allSatisfy { $0.hasPrefix("│ ↪ ") })
  #expect(shown.contains { $0.contains("reason") })
  #expect(shown.allSatisfy { !$0.hasPrefix("│ reason:") })
}

@Test(.timeLimit(.minutes(1))) func cardValueIsExactAsciiLiteral() {
  let shown = rows(of: [ApprovalField(label: "v", value: "a  b\"\n日")], width: 16)
  #expect(shown.count == 2)
  #expect(shown.first?.hasPrefix("│ v: ") == true)
  #expect(shown.dropFirst().allSatisfy { $0.hasPrefix("│ ↪  ") })
  let literal = shown.map { $0.dropFirst(5).dropLast(2) }.joined()
  #expect(String(literal.reversed().drop { $0 == " " }.reversed()) == #""a  b\"\n\u65e5""#)
}

@Test(.timeLimit(.minutes(1))) func cardBoundarySpaceIsVisible() {
  // Long enough that the first row ends at the slash, so the only difference is at the start of the second.
  let start = String(repeating: "x", count: 55) + "&& rm -rf /"
  let shown = ["tmp/cache", " tmp/cache"].map { end in
    rows(of: [ApprovalField(label: "command", value: start + end)], width: 80).map { $0.filter { $0 != " " } }
  }
  #expect(shown[0] != shown[1])
}

/// The part of the value's literal that each row shows, for a label that shares its row with the value.
private func literalParts(of value: String, label: String, width: Int) -> [String] {
  rows(of: [ApprovalField(label: label, value: value)], width: width).map { row in
    let content = String(row.dropFirst(2).dropLast(2).dropFirst(label.count + 2))
    return String(content.reversed().drop { $0 == " " }.reversed())
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["v", "command"])
func cardEscapesNeverSplit(label: String) throws {
  let values = [
    String(repeating: "日\"\\", count: 40), String(repeating: "日 \"  \\   x\n", count: 20),
    "a" + String(repeating: " ", count: 200) + "b",
  ]
  let wholeTokens = try Regex(#"(\\u[0-9a-f]{4}|\\["\\n]|[^\\])*"#)
  for value in values {
    for width in 20...80 {
      let parts = literalParts(of: value, label: label, width: width)
      #expect(parts.allSatisfy { $0.wholeMatch(of: wholeTokens) != nil }, "width \(width): \(parts)")
      #expect(parts.allSatisfy { !$0.hasPrefix(" ") }, "width \(width): \(parts)")
      let decoded = try JSONDecoder().decode(String.self, from: Data(parts.joined().utf8))
      #expect(decoded == value, "width \(width)")
    }
  }
}

@Test(.timeLimit(.minutes(1))) func cardTooNarrowForAnEscapeStillShowsAllOfIt() {
  for width in 7...11 {
    let shown = rows(of: [ApprovalField(label: "v", value: "日 ")], width: width)
    let parts = shown.map { String($0.dropFirst(4).dropLast(2).reversed().drop { $0 == " " }.reversed()) }
    let text = parts.joined()
    #expect(text.hasSuffix(#"\u65e5\u0020""#) || text.hasSuffix(#"\u65e5 ""#), "width \(width): \(shown)")
  }
}

@Test(.timeLimit(.minutes(1))) func cardValueEscapesEverythingOutsidePrintableASCII() {
  let value = "\\\t\u{7F}\u{85}\u{202E}😀"
  let shown = rows(of: [ApprovalField(label: "v", value: value)], width: 80)
  #expect(shown.first?.contains(#"v: "\\\u0009\u007f\u0085\u202e\ud83d\ude00""#) == true)
}

@Test(.timeLimit(.minutes(1))) func cardRowsFitWidth() {
  let hostile = ApprovalCard(
    title: String(repeating: "title ", count: 20),
    fields: [
      ApprovalField(label: "command", value: String(repeating: "日 👨‍👩‍👧 x", count: 20)),
      ApprovalField(label: String(repeating: "long", count: 8), value: "v"),
    ],
    choices: [String(repeating: "choice ", count: 20)])
  for width in [20, 40, 80] {
    let output = Renderer(width: width, color: false).render(.approval(hostile))
    #expect(lines(output).allSatisfy { displayWidth(String($0)) == width })
  }
}

@Test(.timeLimit(.minutes(1))) func colorModeKeepsEveryCharacter() {
  for text in ["x = 2**10 + y**2", "def f(**kwargs)", "`a` **b**"] {
    for width in [10, 40] {
      var colored = Renderer(width: width, color: true).render(.assistantText(text))
      for code in ["[0m", "[1m", "[2m"] { colored = colored.replacing(escape + code, with: "") }
      #expect(colored == Renderer(width: width, color: false).render(.assistantText(text)))
    }
  }
}

/// What the calling thread has spent on the CPU, which other work on the machine does not add to.
private func threadCPUTime() -> Duration {
  var spec = timespec()
  clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec)
  return .seconds(Int64(spec.tv_sec)) + .nanoseconds(Int64(spec.tv_nsec))
}

/// Runs `work` on a thread of its own, so that long synchronous work holds none of the threads that all the tests
/// share for their tasks.
private func onItsOwnThread(_ work: @escaping @Sendable () throws -> Void) async throws {
  try await withCheckedThrowingContinuation { continuation in
    Thread.detachNewThread { continuation.resume(with: Result { try work() }) }
  }
}

/// Chunking a value has to be linear in its length, or a long card takes minutes: ten times the value must cost
/// about ten times the CPU time, where copying what is left at every row costs far more.
@Test(.timeLimit(.minutes(1)), arguments: [" ", "if x != \"a\\b\" { run(x) }\n"])
func longCardValueRendersPromptly(unit: String) async throws {
  let short = String(repeating: unit, count: 20_000 / unit.utf8.count)
  let long = String(repeating: short, count: 10)
  try await onItsOwnThread {
    func cost(of value: String) throws -> Duration {
      let start = threadCPUTime()
      let parts = literalParts(of: value, label: "v", width: 80)
      let spent = threadCPUTime() - start
      #expect(try JSONDecoder().decode(String.self, from: Data(parts.joined().utf8)) == value)
      return spent
    }
    let shortCost = try cost(of: short)
    let start = ContinuousClock.now
    let longCost = try cost(of: long)
    // Only a cap against a hang: the ratio is what shows the growth.
    #expect(ContinuousClock.now - start < .seconds(20))
    #expect(longCost < shortCost * 30, "short value: \(shortCost), ten times as long: \(longCost)")
  }
}

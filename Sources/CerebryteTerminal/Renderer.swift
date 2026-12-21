/// One piece of the conversation as it is printed to the scrollback.
public enum Block: Sendable {
  case operatorMessage(String)
  case assistantText(String)
  case toolCall(String)
  case notice(String)
  case approval(ApprovalCard)
}

/// A question the person must answer before something runs.
public struct ApprovalCard: Sendable {
  public var title: String
  public var lines: [String]
  public var choices: [String]

  public init(title: String, lines: [String], choices: [String]) {
    self.title = title
    self.lines = lines
    self.choices = choices
  }
}

/// Turns blocks into terminal output. Only an approval card starts a line with its own frame: every other line
/// starts with a marker or two spaces, so text from a model cannot pass for a card. The only escape sequences in
/// the output are the ones written here, and there are none without `color`.
public struct Renderer: Sendable {
  private struct Style: Equatable {
    var bold = false
    var dim = false

    var codes: String { (bold ? "\u{1B}[1m" : "") + (dim ? "\u{1B}[2m" : "") }
  }

  private struct Cell {
    var character: Character
    var style = Style()
  }

  private static let inverse = "\u{1B}[7m"
  private static let reset = "\u{1B}[0m"

  private let width: Int
  private let color: Bool

  public init(width: Int, color: Bool) {
    self.width = width
    self.color = color
  }

  /// The block's lines, each ending with a line feed.
  public func render(_ block: Block) -> String {
    let lines =
      switch block {
      case .operatorMessage(let text): marked(text, marker: "> ")
      case .notice(let text): marked(text, marker: "! ")
      case .assistantText(let text): assistant(text)
      case .toolCall(let text): ["● " + truncated(SafeText.printable(text))]
      case .approval(let card): box(card)
      }
    return lines.map { $0 + "\n" }.joined()
  }

  private var contentWidth: Int { width - 2 }

  private func marked(_ text: String, marker: String) -> [String] {
    wrap(SafeText.displayable(text), width: contentWidth).map { marker + $0 }
  }

  private func assistant(_ text: String) -> [String] {
    var inFence = false
    let lines = SafeText.displayable(text).split(separator: "\n", omittingEmptySubsequences: false)
    let wrapped = lines.flatMap { line -> [String] in
      let isFence = line.drop(while: { $0 == " " }).hasPrefix("```")
      let cells = cells(of: line, isCode: inFence || isFence)
      if isFence { inFence.toggle() }
      return wrapRanges(cells.map(\.character), width: contentWidth).map { painted(cells[$0]) }
    }
    return wrapped.enumerated().map { index, line in (index == 0 ? "⏺ " : "  ") + line }
  }

  /// A line's characters with their styles. Without color the markdown markers stay, as plain text.
  private func cells(of line: Substring, isCode: Bool) -> [Cell] {
    let characters = Array(line)
    guard color else { return characters.map { Cell(character: $0) } }
    guard !isCode else { return characters.map { Cell(character: $0, style: Style(dim: true)) } }

    // Found once, so that a long line of unclosed markers is not searched again from each of them.
    let lastClosing = characters.indices.last { closesBold(characters, at: $0) } ?? 0
    var cells: [Cell] = []
    var bold = false
    var index = 0
    while index < characters.count {
      if characters[index] == "`", let close = characters[(index + 1)...].firstIndex(of: "`"),
        close > index + 1
      {
        cells += characters[(index + 1)..<close].map {
          Cell(character: $0, style: Style(bold: bold, dim: true))
        }
        index = close + 1
      } else if bold
        ? closesBold(characters, at: index) : opensBold(characters, at: index, lastClosing: lastClosing)
      {
        bold.toggle()
        index += 2
      } else {
        cells.append(Cell(character: characters[index], style: Style(bold: bold)))
        index += 1
      }
    }
    return cells
  }

  private func isBoldMarker(_ characters: [Character], at index: Int) -> Bool {
    index + 1 < characters.count && characters[index] == "*" && characters[index + 1] == "*"
  }

  /// An opening marker touches the text after it and has a closing one later on the line.
  private func opensBold(_ characters: [Character], at index: Int, lastClosing: Int) -> Bool {
    isBoldMarker(characters, at: index) && lastClosing >= index + 3 && !characters[index + 2].isWhitespace
  }

  private func closesBold(_ characters: [Character], at index: Int) -> Bool {
    isBoldMarker(characters, at: index) && index > 0 && !characters[index - 1].isWhitespace
  }

  /// The cells as text, with each styled run opened and closed within the line.
  private func painted(_ cells: ArraySlice<Cell>) -> String {
    var output = ""
    var style = Style()
    for cell in cells {
      if cell.style != style {
        if style != Style() { output += Self.reset }
        style = cell.style
        output += style.codes
      }
      output.append(cell.character)
    }
    return style == Style() ? output : output + Self.reset
  }

  /// `text` cut to one line, since a line the terminal wrapped itself would start at column 0.
  private func truncated(_ text: String) -> String {
    guard displayWidth(text) > contentWidth else { return text }
    var kept = ""
    var used = 1
    for character in text {
      used += displayWidth(String(character))
      if used > contentWidth { break }
      kept.append(character)
    }
    return kept + "…"
  }

  private func box(_ card: ApprovalCard) -> [String] {
    let inner = max(width - 4, 1)
    let rule = String(repeating: "─", count: inner + 2)
    func rows(_ text: String, isTitle: Bool = false) -> [String] {
      wrap(SafeText.printable(text), width: inner).map { line in
        let padding = String(repeating: " ", count: max(inner - displayWidth(line), 0))
        let shown = isTitle && color ? Self.inverse + line + Self.reset : line
        return "│ " + shown + padding + " │"
      }
    }
    return ["╭" + rule + "╮"] + rows(card.title, isTitle: true)
      + (card.lines + card.choices).flatMap { rows($0) }
      + ["╰" + rule + "╯"]
  }
}

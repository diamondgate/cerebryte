/// One piece of the conversation as it is printed to the scrollback.
public enum Block: Sendable {
  case operatorMessage(String)
  case assistantText(String)
  /// A tool call, and once it has one, what became of it, which is never cut: only the call is, to fit.
  case toolCall(String, outcome: String? = nil)
  case notice(String)
  case approval(ApprovalCard)
}

/// One named value of what an approval is asked for.
public struct ApprovalField: Equatable, Sendable {
  public var label: String
  /// Shown exactly, as an ASCII string literal, so it can come from anywhere.
  public var value: String

  public init(label: String, value: String) {
    self.label = label
    self.value = value
  }
}

/// A question the person must answer before something runs. The title, labels and choices are the program's own
/// words; anything from a model or a tool belongs in a field's value.
public struct ApprovalCard: Sendable {
  public var title: String
  public var fields: [ApprovalField]
  public var choices: [String]

  public init(title: String, fields: [ApprovalField], choices: [String]) {
    self.title = title
    self.fields = fields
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
  private static let escapedSpace = "\\u0020"
  /// The length of a `\uXXXX` escape.
  private static let longestToken = 6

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
      case .toolCall(let call, let outcome): toolLines(call, outcome: outcome)
      case .approval(let card): box(card)
      }
    return lines.map { $0 + "\n" }.joined()
  }

  private var contentWidth: Int { width - 2 }

  /// `● call → outcome` on one line, the call cut to make room; or, when the outcome leaves no room for even the
  /// start of the call, the call cut on its line and the outcome wrapped on the lines after.
  private func toolLines(_ call: String, outcome: String?) -> [String] {
    let call = SafeText.printable(call)
    guard let outcome else { return ["● " + truncated(call, width: contentWidth)] }
    let ending = "→ " + SafeText.printable(outcome)
    let room = contentWidth - 1 - displayWidth(ending)
    // A character of the call and the mark of its cut.
    guard room >= 2 else {
      return ["● " + truncated(call, width: contentWidth)]
        + wrap(ending, width: contentWidth).map { "  " + $0 }
    }
    return ["● " + truncated(call, width: room) + " " + ending]
  }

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

  /// A line's characters with their styles. Styling never adds or removes a character, so the markdown markers
  /// stay: what looks like a marker can be part of an expression or a command.
  private func cells(of line: Substring, isCode: Bool) -> [Cell] {
    let characters = Array(line)
    var cells = characters.map { Cell(character: $0) }
    guard color else { return cells }
    guard !isCode else { return characters.map { Cell(character: $0, style: Style(dim: true)) } }

    // Found once, so that a long line of unclosed markers is not searched again from each of them.
    let lastClosing = characters.indices.last { closesBold(characters, at: $0) } ?? 0
    var boldStart: Int?
    var index = 0
    while index < characters.count {
      if characters[index] == "`", let close = characters[(index + 1)...].firstIndex(of: "`"),
        close > index + 1
      {
        for position in index...close { cells[position].style.dim = true }
        index = close + 1
      } else if let start = boldStart, closesBold(characters, at: index) {
        for position in start..<index + 2 { cells[position].style.bold = true }
        boldStart = nil
        index += 2
      } else if boldStart == nil, opensBold(characters, at: index, lastClosing: lastClosing) {
        boldStart = index
        index += 2
      } else {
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

  private func box(_ card: ApprovalCard) -> [String] {
    let inner = max(width - 4, 1)
    let rule = String(repeating: "─", count: inner + 2)
    func row(_ content: String, isTitle: Bool = false) -> String {
      let padding = String(repeating: " ", count: max(inner - displayWidth(content), 0))
      let shown = isTitle && color ? Self.inverse + content + Self.reset : content
      return "│ " + shown + padding + " │"
    }
    func wrapped(_ text: String) -> [String] { wrap(SafeText.printable(text), width: inner) }

    return ["╭" + rule + "╮"]
      + wrapped(card.title).map { row($0, isTitle: true) }
      + card.fields.flatMap { fieldLines($0, width: inner) }.map { row($0) }
      + card.choices.flatMap(wrapped).map { row($0) }
      + ["╰" + rule + "╯"]
  }

  /// `label: value`, with the value cut at the width, between its escapes, and nothing dropped. Every further line
  /// is marked and indented, so that no part of a value can pass for a field or a choice of its own.
  private func fieldLines(_ field: ApprovalField, width: Int) -> [String] {
    let name = SafeText.printable(field.label) + ":"
    var prefix = name + " "
    var indent = displayWidth(prefix)
    var lines: [String] = []
    if indent + Self.longestToken > width {
      lines = wrap(name, width: width)
      prefix = "↪ "
      indent = 2
    }

    var tokens = literalTokens(field.value)
    var start = 0
    while start < tokens.count {
      lines.append(prefix + takeRow(from: &tokens, at: &start, width: max(width - indent, 1)))
      prefix = "↪ " + String(repeating: " ", count: max(indent - 2, 0))
    }
    return lines
  }

  /// Takes from `start` as many of `tokens` as make a row of at most `width` columns, and moves `start` past
  /// them. A space that would start or end the row is written as its escape, since a reader cannot tell it from
  /// the padding around the row. What is left of a token too wide for a row stays at `start`.
  private func takeRow(from tokens: inout [String], at start: inout Int, width: Int) -> String {
    var row: [String] = []
    var used = 0
    while start < tokens.count {
      let token = row.isEmpty && tokens[start] == " " ? Self.escapedSpace : tokens[start]
      guard used + token.count <= width else { break }
      row.append(token)
      used += token.count
      start += 1
    }
    while row.last == " " {
      if used - 1 + Self.escapedSpace.count <= width {
        row[row.count - 1] = Self.escapedSpace
      } else {
        row.removeLast()
        used -= 1
        start -= 1
      }
    }
    guard row.isEmpty, start < tokens.count else { return row.joined() }

    // Wider than a whole row, which only a very narrow card has: cut, since nothing may be left out.
    let token = tokens[start] == " " ? Self.escapedSpace : tokens[start]
    let rest = String(token.dropFirst(width))
    if rest.isEmpty { start += 1 } else { tokens[start] = rest }
    return String(token.prefix(width))
  }

  /// `text` as a quoted JSON string of printable ASCII only, which every terminal measures the same way and which
  /// hides no character. Each element is one character or one escape.
  private func literalTokens(_ text: String) -> [String] {
    var tokens = ["\""]
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": tokens.append("\\\"")
      case "\\": tokens.append("\\\\")
      case "\n": tokens.append("\\n")
      case " "..."~": tokens.append(String(scalar))
      default:
        for unit in scalar.utf16 {
          let hex = String(unit, radix: 16)
          tokens.append("\\u" + String(repeating: "0", count: 4 - hex.count) + hex)
        }
      }
    }
    return tokens + ["\""]
  }
}

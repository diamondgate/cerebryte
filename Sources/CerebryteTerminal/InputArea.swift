/// The prompt, the text being typed and a status line, redrawn in place below the scrollback. Every row is broken
/// and the cursor placed here, since the terminal does not wrap while the program owns it.
public struct InputArea: Sendable {
  private static let prompt = "❯ "
  /// Under the text of the first row, so that no typed line starts at the prompt's column.
  private static let indent = "  "
  private static let promptWidth = 2

  /// The rows between the top of the drawn area and the cursor, which is where the terminal's cursor was left.
  private var rowsAboveCursor = 0

  public init() {}

  /// Replaces what was drawn before and leaves the cursor at the editor's. Input too tall for the terminal is shown
  /// as a window around the cursor, because rows scrolled off the screen cannot be erased.
  public mutating func redraw(editor: LineEditor, status: String?, width: Int, height: Int) -> String {
    let erasure = clear()
    let input = layout(editor, width: width - Self.promptWidth)
    let allRows = input.rows.enumerated().map { index, row in (index == 0 ? Self.prompt : Self.indent) + row }
    // One row is left for the status and one for the scrollback.
    var (rows, cursorRow) = window(allRows, cursorRow: input.cursorRow, limit: max(height - 2, 1))
    if let status {
      let shown = truncated(SafeText.printable(status), width: width - Self.indent.count)
      // Indented like every other line: only an approval card starts at column 0.
      rows.append(Self.indent + "\u{1B}[2m" + shown + "\u{1B}[0m")
    }

    rowsAboveCursor = cursorRow
    return erasure + rows.joined(separator: "\r\n") + up(rows.count - 1 - cursorRow) + "\r"
      + "\u{1B}[\(Self.promptWidth + input.cursorColumn)C"
  }

  /// Erases what was drawn and leaves the cursor where its first row was.
  public mutating func clear() -> String {
    let erasure = "\r" + up(rowsAboveCursor) + "\u{1B}[J"
    rowsAboveCursor = 0
    return erasure
  }

  /// Makes the next draw a first one, erasing nothing above the cursor. The caller calls it after a resize, having
  /// written `\r\n`, because reflow makes the remembered rows wrong.
  public mutating func forgetDrawnRows() {
    rowsAboveCursor = 0
  }

  /// Prints `rendered`, which ends with a line break, above the area.
  public mutating func printAbove(
    _ rendered: String, editor: LineEditor, status: String?, width: Int, height: Int
  ) -> String {
    clear() + rendered + redraw(editor: editor, status: status, width: width, height: height)
  }

  /// A count of zero is left out, because a terminal takes it to mean one.
  private func up(_ count: Int) -> String {
    count > 0 ? "\u{1B}[\(count)A" : ""
  }

  /// At most `limit` of the rows, the cursor's among them, and the cursor's place in those. A first row of `…`
  /// stands for the rows hidden above, unless there is room for the cursor's row only.
  private func window(_ rows: [String], cursorRow: Int, limit: Int) -> (rows: [String], cursorRow: Int) {
    guard rows.count > limit else { return (rows, cursorRow) }
    guard cursorRow >= limit else { return (Array(rows[..<limit]), cursorRow) }
    guard limit > 1 else { return ([rows[cursorRow]], 0) }
    return ([Self.indent + "…"] + rows[(cursorRow - limit + 2)...cursorRow], limit - 1)
  }

  /// The editor's text as rows of at most `width` columns, and the cell its cursor is in.
  private func layout(_ editor: LineEditor, width: Int) -> (rows: [String], cursorRow: Int, cursorColumn: Int)
  {
    let width = max(width, 1)
    var rows: [String] = []
    var cursorRow = 0
    var cursorColumn = 0
    // The cursor's offset from the start of the line being laid out.
    var offset = editor.cursor
    for line in editor.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let characters = Array(line)
      let ranges = wrapRanges(characters, width: width)
      var lineRows = ranges.map { String(characters[$0]) }
      if 0...characters.count ~= offset {
        var row = ranges.lastIndex { $0.lowerBound <= offset } ?? 0
        var column = displayWidth(String(characters[min(ranges[row].lowerBound, offset)..<offset]))
        // Past the last column, where a row is full or spaces were dropped at its break.
        if column >= width {
          row += 1
          column = 0
          if row == lineRows.count { lineRows.append("") }
        }
        cursorRow = rows.count + row
        cursorColumn = column
      }
      offset -= characters.count + 1
      rows += lineRows
    }
    return (rows, cursorRow, cursorColumn)
  }
}

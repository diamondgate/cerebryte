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

  /// Replaces what was drawn before and leaves the cursor at the editor's.
  public mutating func redraw(editor: LineEditor, status: String?, width: Int) -> String {
    let erasure = clear()
    let input = layout(editor, width: width - Self.promptWidth)
    var rows = input.rows.enumerated().map { index, row in (index == 0 ? Self.prompt : Self.indent) + row }
    if let status {
      rows.append("\u{1B}[2m" + truncated(SafeText.printable(status), width: width) + "\u{1B}[0m")
    }

    rowsAboveCursor = input.cursorRow
    return erasure + rows.joined(separator: "\r\n") + up(rows.count - 1 - input.cursorRow) + "\r"
      + "\u{1B}[\(Self.promptWidth + input.cursorColumn)C"
  }

  /// Erases what was drawn and leaves the cursor where its first row was.
  public mutating func clear() -> String {
    let erasure = "\r" + up(rowsAboveCursor) + "\u{1B}[J"
    rowsAboveCursor = 0
    return erasure
  }

  /// Prints `rendered`, which ends with a line break, above the area.
  public mutating func printAbove(
    _ rendered: String, editor: LineEditor, status: String?, width: Int
  ) -> String {
    clear() + rendered + redraw(editor: editor, status: status, width: width)
  }

  /// A count of zero is left out, because a terminal takes it to mean one.
  private func up(_ count: Int) -> String {
    count > 0 ? "\u{1B}[\(count)A" : ""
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

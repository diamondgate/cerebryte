import CerebryteTerminal

/// The terminal as the app draws it: blocks printed into the scrollback, and below them the input area, redrawn in
/// place. What changes is gathered and handed over as one write, so that the app can redraw once per input.
struct Screen {
  private let device: any TerminalDevice
  private var area = InputArea()
  private var pending = ""
  private var needsRedraw = false
  /// The terminal changed size: reflow has moved the rows drawn, so the next write starts on a line of its own.
  private var resized = false
  /// Whether an approval card was ever printed. Nothing but a `Block.approval` prints one.
  private(set) var cardDrawn = false

  init(device: any TerminalDevice) {
    self.device = device
  }

  var width: Int { device.size().columns }

  private var renderer: Renderer { Renderer(width: width, color: device.colorAllowed) }

  mutating func print(_ block: Block) {
    if case .approval = block { cardDrawn = true }
    pending += renderer.render(block)
  }

  /// Prints rows that ``rows(of:)`` gave.
  mutating func print(rows: some Sequence<String>) {
    for row in rows { pending += row + "\n" }
  }

  /// The rows `block` takes at the current width.
  func rows(of block: Block) -> [String] {
    let lines = renderer.render(block).split(separator: "\n", omittingEmptySubsequences: false)
    return lines.dropLast().map(String.init)
  }

  mutating func setNeedsRedraw() {
    needsRedraw = true
  }

  mutating func noteResize() {
    area.forgetDrawnRows()
    resized = true
    needsRedraw = true
  }

  /// What to write for everything since the last call, or nil when nothing changed.
  mutating func output(editor: LineEditor, status: String?) -> String? {
    let (columns, rows) = device.size()
    defer {
      pending = ""
      needsRedraw = false
      resized = false
    }
    let lead = resized ? "\r\n" : ""
    if !pending.isEmpty {
      return lead + area.printAbove(pending, editor: editor, status: status, width: columns, height: rows)
    }
    return needsRedraw
      ? lead + area.redraw(editor: editor, status: status, width: columns, height: rows) : nil
  }

  /// Erases the input area and prints what is left to print, leaving the cursor below it for the shell.
  mutating func close() -> String {
    defer { pending = "" }
    return area.clear() + pending
  }
}

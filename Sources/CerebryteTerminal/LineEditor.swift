/// What a key asks of the program beyond the change it made to the text.
public enum EditorEvent: Equatable, Sendable {
  case none
  case submit(String)
  case interrupt, cleared, quit
  /// The text was replaced by walking the history.
  case historyChanged
  /// Input was left out, being over the cap or a paste that was cut short, and the person should be told.
  case refused
}

/// The text being typed, its cursor and the history of what was submitted. The text is always safe to display.
public struct LineEditor: Sendable {
  public static let maximumInputBytes = 65_536

  public private(set) var text = ""
  /// The number of graphemes before the cursor.
  public private(set) var cursor = 0

  private var history: [String]
  /// The history entry being shown, or nil while the person's own draft is.
  private var historyIndex: Int?
  private var draft = ""
  private var followsControlC = false

  public init(history: [String] = []) {
    self.history = history
  }

  public mutating func apply(_ key: Key) -> EditorEvent {
    let repeatsControlC = followsControlC
    followsControlC = key == .controlC

    switch key {
    case .character(let character): return insert(String(character))
    // A paste that was cut short is refused whole: part of a command or a document can mean something else.
    case .paste(let pasted, let truncated): return truncated ? .refused : insert(pasted)
    case .newline: return insert("\n")
    case .enter: return submit()
    case .escape: return .interrupt
    case .controlC:
      if text.isEmpty { return repeatsControlC ? .quit : .none }
      reset()
      return .cleared
    case .controlD:
      if text.isEmpty { return .quit }
      delete(cursor..<cursor + 1)
    case .delete: delete(cursor..<cursor + 1)
    case .backspace: delete(cursor - 1..<cursor)
    case .controlW: delete(previousWordStart..<cursor)
    case .controlU: delete(lineStart..<cursor)
    case .controlK: delete(cursor..<lineEnd)
    case .left: cursor = max(cursor - 1, 0)
    case .right: cursor = min(cursor + 1, text.count)
    case .wordLeft: cursor = previousWordStart
    case .wordRight: cursor = nextWordEnd
    case .home, .controlA: cursor = lineStart
    case .end, .controlE: cursor = lineEnd
    case .up: return recallOlder()
    case .down: return recallNewer()
    case .tab, .controlO: break
    }
    return .none
  }

  private var lineStart: Int {
    Array(text)[..<cursor].lastIndex(where: \.isNewline).map { $0 + 1 } ?? 0
  }

  private var lineEnd: Int {
    let characters = Array(text)
    return characters[cursor...].firstIndex(where: \.isNewline) ?? characters.count
  }

  private var previousWordStart: Int {
    let characters = Array(text)
    var index = cursor
    while index > 0, characters[index - 1].isWhitespace { index -= 1 }
    while index > 0, !characters[index - 1].isWhitespace { index -= 1 }
    return index
  }

  private var nextWordEnd: Int {
    let characters = Array(text)
    var index = cursor
    while index < characters.count, characters[index].isWhitespace { index += 1 }
    while index < characters.count, !characters[index].isWhitespace { index += 1 }
    return index
  }

  private mutating func insert(_ raw: String) -> EditorEvent {
    let inserted = SafeText.displayable(raw)
    guard text.utf8.count + inserted.utf8.count <= Self.maximumInputBytes else { return .refused }
    replaceText(beforeCursor: text.prefix(cursor) + inserted, afterCursor: String(text.dropFirst(cursor)))
    return .none
  }

  private mutating func delete(_ range: Range<Int>) {
    let range = range.clamped(to: 0..<text.count)
    replaceText(
      beforeCursor: String(text.prefix(range.lowerBound)),
      afterCursor: String(text.dropFirst(range.upperBound)))
  }

  /// Joining the two halves can merge graphemes, so the cursor is placed after the grapheme holding the last
  /// scalar before it.
  private mutating func replaceText(beforeCursor: String, afterCursor: String) {
    text = beforeCursor + afterCursor
    var remaining = beforeCursor.unicodeScalars.count
    cursor = 0
    for character in text {
      guard remaining > 0 else { break }
      remaining -= character.unicodeScalars.count
      cursor += 1
    }
  }

  private mutating func submit() -> EditorEvent {
    guard !text.isEmpty else { return .none }
    let submitted = text
    history.append(submitted)
    reset()
    return .submit(submitted)
  }

  private mutating func reset() {
    historyIndex = nil
    replaceText(beforeCursor: "", afterCursor: "")
  }

  private mutating func recallOlder() -> EditorEvent {
    let index = (historyIndex ?? history.count) - 1
    guard index >= 0 else { return .none }
    if historyIndex == nil { draft = text }
    historyIndex = index
    replaceText(beforeCursor: SafeText.displayable(history[index]), afterCursor: "")
    return .historyChanged
  }

  private mutating func recallNewer() -> EditorEvent {
    guard let shown = historyIndex else { return .none }
    let index = shown + 1
    historyIndex = index < history.count ? index : nil
    replaceText(
      beforeCursor: index < history.count ? SafeText.displayable(history[index]) : draft, afterCursor: "")
    return .historyChanged
  }
}

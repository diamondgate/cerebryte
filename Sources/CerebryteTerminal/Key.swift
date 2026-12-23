/// One thing the person did at the keyboard.
public enum Key: Equatable, Sendable {
  case character(Character)
  case enter
  /// Option-Enter, which starts a new line without submitting.
  case newline
  case backspace, delete
  case left, right, up, down, home, end, wordLeft, wordRight
  case escape, tab
  case controlA, controlC, controlD, controlE, controlK, controlU, controlW
  /// Ctrl-O, which the line editor leaves to the program.
  case controlO
  /// Bracketed-paste text with line breaks as line feeds and otherwise as received, so it must be sanitized before
  /// display. `truncated` is true when the text was cut to `KeyDecoder.maximumPasteBytes`.
  case paste(String, truncated: Bool)
}

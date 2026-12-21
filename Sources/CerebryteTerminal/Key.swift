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
  /// Bracketed-paste text exactly as received, so it must be sanitized before display.
  case paste(String)
}

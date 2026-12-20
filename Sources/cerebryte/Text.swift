import Foundation

/// What the commands print. Everything the coordinator says is printed only as text that cannot drive the terminal
/// or forge a line: the coordinator holds no authority, and one that was taken over could try.
enum Text {
  /// `text` with every control and format character, line breaks among them, replaced by `?`.
  static func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { isUnsafe($0) ? "?" : $0 }))
  }

  /// JSON as the API answered it, with every control and format character inside its strings written as a
  /// `\u` escape, which is the same JSON. Only for bytes that decoded as JSON already: outside strings, JSON has
  /// no such characters.
  static func terminalSafe(json: Data) -> String {
    var safe = ""
    for scalar in String(decoding: json, as: UTF8.self).unicodeScalars {
      if isUnsafe(scalar), !["\n", "\r", "\t"].contains(scalar) {
        for unit in String(scalar).utf16 { safe += String(format: "\\u%04x", unit) }
      } else {
        safe.unicodeScalars.append(scalar)
      }
    }
    return safe.hasSuffix("\n") ? safe : safe + "\n"
  }

  /// Unix seconds as an ISO 8601 time in UTC.
  static func time(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(seconds)).ISO8601Format()
  }

  /// Control characters (C0, DEL, C1) and format characters, such as bidirectional overrides and tags.
  private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    [.control, .format].contains(scalar.properties.generalCategory)
  }
}

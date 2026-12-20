import Foundation

/// What the commands print. Everything the coordinator says is printed only as text that cannot drive the terminal
/// or forge a line: the coordinator holds no authority, and one that was taken over could try.
enum Text {
  /// `text` with every character a terminal would act on, line breaks among them, replaced by `?`.
  static func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { isUnsafe($0) ? "?" : $0 }))
  }

  /// JSON as the API answered it, keys the schema does not define among it, with every character a terminal would
  /// act on inside its strings written as a `\u` escape, which is the same JSON; nil when it is not JSON in UTF-8.
  /// Outside strings, JSON has no such characters but the line breaks and tabs that are its whitespace.
  static func terminalSafe(json: Data) -> String? {
    guard String(validating: json, as: UTF8.self) != nil,
      (try? JSONSerialization.jsonObject(with: json)) != nil
    else { return nil }
    var safe = ""
    var inString = false
    var escaped = false
    for scalar in String(decoding: json, as: UTF8.self).unicodeScalars {
      if isUnsafe(scalar) {
        // Outside strings, only JSON's own whitespace; anything else there is not JSON as the API writes it.
        guard inString else {
          guard ["\n", "\r", "\t"].contains(scalar) else { return nil }
          safe.unicodeScalars.append(scalar)
          continue
        }
        for unit in String(scalar).utf16 { safe += String(format: "\\u%04x", unit) }
        continue
      }
      safe.unicodeScalars.append(scalar)
      if escaped {
        escaped = false
      } else if inString, scalar == "\\" {
        escaped = true
      } else if scalar == "\"" {
        inString.toggle()
      }
    }
    return safe.hasSuffix("\n") ? safe : safe + "\n"
  }

  /// Unix seconds as an ISO 8601 time in UTC.
  static func time(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(seconds)).ISO8601Format()
  }

  /// Control characters (C0, DEL, C1), format characters such as bidirectional overrides and tags, the line and
  /// paragraph separators, and code points not yet assigned, which a later terminal could give any meaning.
  private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    [.control, .format, .lineSeparator, .paragraphSeparator, .unassigned].contains(
      scalar.properties.generalCategory)
  }
}

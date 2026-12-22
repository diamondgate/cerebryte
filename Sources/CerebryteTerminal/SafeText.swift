/// Text from outside, such as a model's answer or a tool's result, made unable to drive the terminal.
public enum SafeText {
  /// `text` with every character a terminal would act on, line breaks among them, replaced by `?`.
  public static func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { isUnsafe($0) ? "?" : $0 }))
  }

  /// `text` as `printable` leaves it, for text shown over several lines: line feeds are kept, a carriage return
  /// with a line feed becomes a line feed, each tab becomes four spaces, and zero-width joiners are kept so that
  /// joined emoji stay whole.
  public static func displayable(_ text: String) -> String {
    var output = String.UnicodeScalarView()
    for scalar in text.replacing("\r\n", with: "\n").unicodeScalars {
      switch scalar {
      case "\n", "\u{200D}": output.append(scalar)
      case "\t": output.append(contentsOf: "    ".unicodeScalars)
      default: output.append(isUnsafe(scalar) ? "?" : scalar)
      }
    }
    return String(output)
  }

  /// Control characters (C0, DEL, C1), format characters such as bidirectional overrides and tags, the line and
  /// paragraph separators, and code points not yet assigned, which a later terminal could give any meaning.
  private static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    [.control, .format, .lineSeparator, .paragraphSeparator, .unassigned].contains(
      scalar.properties.generalCategory)
  }
}

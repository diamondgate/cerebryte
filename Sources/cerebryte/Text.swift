import Foundation

/// What the commands print. Everything the coordinator says is printed only as text that cannot drive the terminal
/// or forge a line: the coordinator holds no authority, and one that was taken over could try.
enum Text {
  /// `text` with every character a terminal would act on, line breaks among them, replaced by `?`.
  static func printable(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { isUnsafe($0) ? "?" : $0 }))
  }

  /// JSON as the API answered it, keys the schema does not define among it, with every character a terminal would
  /// act on inside its strings written as a `\u` escape, which is the same JSON; nil when it is not JSON in UTF-8, or
  /// repeats a key in any object. Decoders keep the first of a repeated key and jq the last, so a reader of the JSON
  /// could otherwise see another value than the one the client checked, such as another job's id.
  static func terminalSafe(json: Data) -> String? {
    guard String(validating: json, as: UTF8.self) != nil,
      (try? JSONSerialization.jsonObject(with: json)) != nil
    else { return nil }
    var scan = SafeJSON()
    for scalar in String(decoding: json, as: UTF8.self).unicodeScalars {
      guard scan.take(scalar) else { return nil }
    }
    return scan.output.hasSuffix("\n") ? scan.output : scan.output + "\n"
  }

  /// Unix seconds as an ISO 8601 time in UTC.
  static func time(_ seconds: Int64) -> String {
    Date(timeIntervalSince1970: TimeInterval(seconds)).ISO8601Format()
  }

  /// Control characters (C0, DEL, C1), format characters such as bidirectional overrides and tags, the line and
  /// paragraph separators, and code points not yet assigned, which a later terminal could give any meaning.
  fileprivate static func isUnsafe(_ scalar: Unicode.Scalar) -> Bool {
    [.control, .format, .lineSeparator, .paragraphSeparator, .unassigned].contains(
      scalar.properties.generalCategory)
  }
}

/// One pass over JSON that parsed already: it writes the JSON out with the characters inside strings that a terminal
/// would act on escaped, and refuses an object that repeats a key.
private struct SafeJSON {
  /// An open object: the keys it holds so far, unescaped, and whether its next string is a key.
  private struct Object {
    var keys: Set<String> = []
    var expectsKey = true
  }

  private(set) var output = ""
  private var inString = false
  private var escaped = false
  /// The raw text of the key being read, quotes and escapes included.
  private var key: String?
  /// The open containers, outermost first: an object, or nil for an array.
  private var containers: [Object?] = []

  /// Takes the next character; false when the JSON is to be refused.
  mutating func take(_ scalar: Unicode.Scalar) -> Bool {
    if inString { return takeInString(scalar) }
    if Text.isUnsafe(scalar) {
      // Outside strings, only JSON's own whitespace; anything else there is not JSON as the API writes it.
      guard ["\n", "\r", "\t"].contains(scalar) else { return false }
      output.unicodeScalars.append(scalar)
      return true
    }
    output.unicodeScalars.append(scalar)
    switch scalar {
    case "\"":
      inString = true
      if case .some(.some(let object)) = containers.last, object.expectsKey { key = "\"" }
    case "{": containers.append(Object())
    case "[": containers.append(nil)
    case "}", "]": _ = containers.popLast()
    case ",": setExpectsKey(true)
    case ":": setExpectsKey(false)
    default: break
    }
    return true
  }

  private mutating func takeInString(_ scalar: Unicode.Scalar) -> Bool {
    key?.unicodeScalars.append(scalar)
    if Text.isUnsafe(scalar) {
      for unit in String(scalar).utf16 { output += String(format: "\\u%04x", unit) }
      return true
    }
    output.unicodeScalars.append(scalar)
    if escaped {
      escaped = false
    } else if scalar == "\\" {
      escaped = true
    } else if scalar == "\"" {
      inString = false
      if let literal = key {
        key = nil
        return recordKey(literal)
      }
    }
    return true
  }

  /// Records a key of the innermost object, compared once unescaped, as Swift compares strings: keys that are
  /// canonically equivalent, and look the same, count as one. False when the object holds it already.
  private mutating func recordKey(_ literal: String) -> Bool {
    guard
      let name = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed)
        as? String,
      let index = containers.indices.last, var object = containers[index]
    else { return false }
    guard object.keys.insert(name).inserted else { return false }
    containers[index] = object
    return true
  }

  private mutating func setExpectsKey(_ expectsKey: Bool) {
    guard let index = containers.indices.last, var object = containers[index] else { return }
    object.expectsKey = expectsKey
    containers[index] = object
  }
}

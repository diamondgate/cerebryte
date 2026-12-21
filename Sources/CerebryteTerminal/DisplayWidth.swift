/// The columns `text` takes on a terminal, counted per grapheme: two for East Asian wide and emoji graphemes,
/// none for one made only of combining marks or other invisible scalars, and one for any other.
public func displayWidth(_ text: String) -> Int {
  text.reduce(0) { $0 + displayWidth($1) }
}

/// `text` as lines no wider than `width` columns, broken at line breaks, then at spaces where possible, and never
/// within a grapheme. A grapheme wider than `width` gets a line of its own. The spaces at a break are dropped.
public func wrap(_ text: String, width: Int) -> [String] {
  text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).flatMap { line in
    let characters = Array(line)
    return wrapRanges(characters, width: width).map { String(characters[$0]) }
  }
}

/// `wrap` for a single line, as the ranges of `characters` that make up each wrapped line.
func wrapRanges(_ characters: [Character], width: Int) -> [Range<Int>] {
  let width = max(width, 1)
  var ranges: [Range<Int>] = []
  var start = 0
  while start < characters.count {
    var end = start
    var used = 0
    while end < characters.count, used + displayWidth(characters[end]) <= width {
      used += displayWidth(characters[end])
      end += 1
    }
    if end == start {
      end += 1
    } else if end < characters.count, characters[end] != " ",
      let space = characters[start..<end].lastIndex(of: " "),
      characters[start..<space].contains(where: { $0 != " " })
    {
      end = space
    }

    var next = end
    var trimmed = end
    if end < characters.count {
      while next < characters.count, characters[next] == " " { next += 1 }
      while trimmed > start, characters[trimmed - 1] == " " { trimmed -= 1 }
    }
    if trimmed > start { ranges.append(start..<trimmed) }
    start = next
  }
  return ranges.isEmpty ? [0..<0] : ranges
}

/// `text` cut to one line of `width` columns, since a line the terminal wrapped itself would start at column 0.
func truncated(_ text: String, width: Int) -> String {
  guard displayWidth(text) > width else { return text }
  var kept = ""
  var used = 1
  for character in text {
    used += displayWidth(String(character))
    if used > width { break }
    kept.append(character)
  }
  return kept + "…"
}

/// East Asian wide and fullwidth blocks. Emoji are recognized by their Unicode properties instead.
private let wideScalars: [ClosedRange<UInt32>] = [
  0x1100...0x115F, 0x2329...0x232A, 0x2E80...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF,
  0xFE10...0xFE19, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x16FE0...0x18DFF, 0x1AFF0...0x1B2FF,
  0x1F200...0x1F2FF, 0x20000...0x3FFFD,
]

private func displayWidth(_ character: Character) -> Int {
  let scalars = character.unicodeScalars
  let isWide = scalars.contains { scalar in
    scalar.properties.isEmojiPresentation || wideScalars.contains { $0.contains(scalar.value) }
  }
  // Variation selector 16 asks for the emoji form of a scalar that is text by default.
  if isWide || (scalars.first?.properties.isEmoji == true && scalars.contains("\u{FE0F}")) { return 2 }

  let isInvisible = scalars.allSatisfy {
    [.nonspacingMark, .enclosingMark, .format, .control, .lineSeparator, .paragraphSeparator].contains(
      $0.properties.generalCategory)
  }
  return isInvisible ? 0 : 1
}

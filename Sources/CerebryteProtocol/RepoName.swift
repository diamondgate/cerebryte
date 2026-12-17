/// Repository names as job payloads name them and grant scopes restrict them: `host/owner/name`, entirely
/// lowercase (docs/spec/job-spec.md, "Payload"). One spelling per repository, so bytewise prefix matching cannot
/// be dodged by case or by path tricks.
public enum RepoName {
  /// Three non-empty segments, each of `a-z`, `0-9`, `.`, `_` and `-`, none of them `.` or `..`.
  public static func isValid(_ value: String) -> Bool {
    let segments = value.utf8.split(separator: slash, omittingEmptySubsequences: false)
    return segments.count == 3 && segments.allSatisfy(isSegment)
  }

  /// A grant scope entry: a repository name, or the prefix of one followed by a single trailing `*`.
  public static func isValidPattern(_ entry: String) -> Bool {
    guard entry.utf8.last == UInt8(ascii: "*") else { return isValid(entry) }
    let segments = entry.utf8.dropLast().split(separator: slash, omittingEmptySubsequences: false)
    // Every segment but the last is complete; the last may still be extended into any segment.
    guard segments.count <= 3, let partial = segments.last else { return false }
    return segments.dropLast().allSatisfy(isSegment) && partial.allSatisfy(isSegmentByte)
  }

  private static let slash = UInt8(ascii: "/")

  private static func isSegment(_ segment: Substring.UTF8View) -> Bool {
    !segment.isEmpty && segment.allSatisfy(isSegmentByte) && !segment.elementsEqual(".".utf8)
      && !segment.elementsEqual("..".utf8)
  }

  private static func isSegmentByte(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."),
      UInt8(ascii: "_"), UInt8(ascii: "-"):
      true
    default: false
    }
  }
}

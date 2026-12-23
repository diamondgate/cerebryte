import CerebryteAgent
import Darwin
import Foundation

/// Whether the tui keeps its conversations on disk.
enum TranscriptMode: String, Codable, Sendable {
  case keep, off
}

/// Why the settings file was refused.
enum TuiSettingsError: Error, Equatable {
  /// The file is not a regular file of this user's with mode 0600, for this reason.
  case unsafeFile(String)
  /// The file cannot be read as settings, for this reason.
  case malformed(String)
}

/// The operator's settings for the tui, from `tui-settings.json` in the state directory:
/// `{"transcripts": "keep" | "off", "retentionDays": 1…3650}`, each member optional. A file of mode 0600 that the
/// user owns, as the rules file is.
struct TuiSettings: Codable, Equatable, Sendable {
  static let fileName = "tui-settings.json"
  static let retentionRange = 1...3650

  var transcripts: TranscriptMode
  /// Transcripts not written to for longer than this many days are deleted.
  var retentionDays: Int

  init(transcripts: TranscriptMode = .keep, retentionDays: Int = 30) {
    self.transcripts = transcripts
    self.retentionDays = retentionDays
  }

  private enum CodingKeys: String, CodingKey {
    case transcripts, retentionDays
  }

  /// Why a document is not settings.
  private struct Refusal: Error {
    let reason: String
  }

  /// Unknown members are refused: a misspelled "transcripts" would otherwise keep what the operator turned off.
  init(from decoder: any Decoder) throws {
    let names = Set([CodingKeys.transcripts, .retentionDays].map(\.rawValue))
    guard case .object(let members) = try decoder.singleValueContainer().decode(JSONValue.self),
      Set(members.keys).isSubset(of: names)
    else { throw Refusal(reason: #"expected an object with only "transcripts" and "retentionDays""#) }
    self.init()
    if let mode = members[CodingKeys.transcripts.rawValue] {
      guard case .string(let name) = mode, let transcripts = TranscriptMode(rawValue: name) else {
        throw Refusal(reason: #"transcripts must be "keep" or "off""#)
      }
      self.transcripts = transcripts
    }
    if let days = members[CodingKeys.retentionDays.rawValue] {
      guard case .integer(let count) = days, Self.retentionRange.contains(Int(clamping: count)) else {
        throw Refusal(
          reason:
            "retentionDays must be a whole number of days from \(Self.retentionRange.lowerBound) to "
            + "\(Self.retentionRange.upperBound)")
      }
      retentionDays = Int(count)
    }
  }

  /// The settings in the file at `path`; the defaults when there is none. `userID` is whose the file must be.
  static func load(at path: String, userID: uid_t = geteuid()) throws(TuiSettingsError) -> TuiSettings {
    let file: (info: stat, contents: Data?)?
    do {
      file = try ConfigFile.read(at: path)
    } catch {
      throw .unsafeFile(error.rawValue)
    }
    guard let file else { return TuiSettings() }
    guard file.info.st_uid == userID else { throw .unsafeFile("belongs to another user") }
    let mode = file.info.st_mode & 0o7777
    guard mode == 0o600 else { throw .unsafeFile("has mode \(octal(mode)), not 0600") }
    guard let data = file.contents else { throw .malformed(ConfigFile.tooLong) }
    do {
      try DuplicateKeyScan.check(data)
    } catch {
      throw .malformed(error.rawValue)
    }
    do {
      return try JSONDecoder().decode(TuiSettings.self, from: data)
    } catch let refusal as Refusal {
      throw .malformed(refusal.reason)
    } catch {
      throw .malformed("not valid JSON")
    }
  }
}

/// A file mode as `ls` and `chmod` spell it, such as 0644.
func octal(_ mode: mode_t) -> String {
  let digits = String(mode, radix: 8)
  return String(repeating: "0", count: max(0, 4 - digits.count)) + digits
}

import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Why the rules file was refused.
public enum RulesFileError: Error, Equatable {
  /// The file at this path has a mode other than 0600.
  case insecureMode(String)
  /// The file at this path belongs to another user.
  case notOwned(String)
  /// The file cannot be read or written as rules, for this reason.
  case malformed(String)
  /// A rule would allow this tool, which can require the operator's presence.
  case allowOnTouchTool(String)
}

/// The operator's rules on disk: `{"rules":[{"effect":"deny","tool":"…","match":{…}}]}`, in a file of mode 0600
/// that the user owns.
public enum RulesFile {
  /// The rules in the file at `path`; none when there is no file.
  public static func load(at path: String) throws(RulesFileError) -> [PermissionRule] {
    let data: Data?
    do {
      guard let attributes = try ConfigFile.attributes(at: path) else { return [] }
      guard ConfigFile.isRegularFile(attributes) else {
        throw RulesFileError.malformed("not a regular file")
      }
      guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
        throw RulesFileError.notOwned(path)
      }
      guard (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600 else {
        throw RulesFileError.insecureMode(path)
      }
      data = try ConfigFile.contents(at: path)
    } catch let error as RulesFileError {
      throw error
    } catch {
      throw .malformed("cannot be read")
    }
    guard let data else { throw .malformed(ConfigFile.tooLong) }
    return try rules(in: data)
  }

  /// Replaces the file at `path` with the file rules among `rules`; built-in and session rules are not kept.
  /// Refuses a rule that allows a tool in `definitions` that can require the operator's presence.
  public static func save(
    _ rules: [PermissionRule], to path: String, definitions: [ToolDefinition]
  ) throws(RulesFileError) {
    let kept = rules.filter { $0.source == .file }
    let touchTools = definitions.filter(\.touchPossible).map(\.name)
    if let refused = kept.first(where: { rule in
      rule.effect == .allow && touchTools.contains { $0.isExactly(rule.tool) }
    }) {
      throw .allowOnTouchTool(refused.tool)
    }
    let document = JSONValue.object([
      "rules": .array(
        kept.map { rule in
          .object([
            "effect": .string(rule.effect.rawValue), "tool": .string(rule.tool), "match": .object(rule.match),
          ])
        })
    ])
    guard let data = try? document.encoded() else { throw .malformed("cannot be written as JSON") }
    guard data.count <= ConfigFile.sizeLimit else { throw .malformed(ConfigFile.tooLong) }
    try replace(path, with: data)
  }

  /// Unknown members are refused: a misspelled "match" would otherwise widen a rule to every call.
  private static func rules(in data: Data) throws(RulesFileError) -> [PermissionRule] {
    guard let document = try? JSONDecoder().decode(JSONValue.self, from: data) else {
      throw .malformed("not valid JSON")
    }
    guard case .object(let members) = document, members.count == 1,
      case .array(let entries) = members["rules"]
    else { throw .malformed(#"expected an object holding only a "rules" array"#) }

    var rules: [PermissionRule] = []
    for (index, entry) in entries.enumerated() {
      guard case .object(let fields) = entry,
        fields.keys.allSatisfy({ ["effect", "tool", "match"].contains($0) }),
        case .string(let effectName) = fields["effect"], let effect = RuleEffect(rawValue: effectName),
        case .string(let tool) = fields["tool"], !tool.isEmpty,
        case .object(let match) = fields["match"] ?? .object([:])
      else { throw .malformed("rule \(index + 1) is not a rule") }
      rules.append(PermissionRule(effect: effect, tool: tool, match: match, source: .file))
    }
    return rules
  }

  /// Writes a new file of mode 0600 beside `path` and renames it into place, so the rules are whole or
  /// unchanged.
  private static func replace(_ path: String, with data: Data) throws(RulesFileError) {
    let temporary = "\(path).\(UUID().uuidString).tmp"
    let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw .malformed("cannot be written") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
      // The umask can only clear bits; fchmod makes the mode exactly 0600 whatever it is.
      guard fchmod(descriptor, 0o600) == 0 else { throw RulesFileError.malformed("cannot be written") }
      try file.write(contentsOf: data)
      try file.synchronize()
      try file.close()
      guard rename(temporary, path) == 0 else { throw RulesFileError.malformed("cannot be written") }
    } catch {
      unlink(temporary)
      throw .malformed("cannot be written")
    }
  }
}

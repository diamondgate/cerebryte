import ArgumentParser
import Foundation

// The parser's own refusals quote the command line: an unexpected argument, an unknown option, a value given to a
// flag or one that does not parse. A key typed in the wrong place, such as in place of a command, would be printed
// back and left in the terminal's scrollback, so those are replaced by a refusal that quotes nothing.

extension ParsableCommand {
  /// ``fullMessage(for:columns:)`` for `error`, from parsing `arguments` as this command's, unless it may quote
  /// them. Then it names the command `arguments` reach, its subcommands or its usage, and its help, and nothing of
  /// what was given.
  public static func fullMessage(for error: any Error, quotingNothingOf arguments: [String]) -> String {
    guard exitCode(for: error) != .success, !arguments.isEmpty, !quotesNothing(error) else {
      return fullMessage(for: error)
    }
    var commands: [any ParsableCommand.Type] = [self]
    var command: any ParsableCommand.Type = self
    for argument in arguments {
      let subcommand = command.configuration.subcommands.first { $0._commandName == argument }
      guard let subcommand else { break }
      command = subcommand
      commands.append(subcommand)
    }
    let path = commands.map { $0._commandName }.joined(separator: " ")
    let subcommands = command.configuration.subcommands.filter { $0.configuration.shouldDisplay }
      .map { $0._commandName }
    let named = subcommands.isEmpty ? "" : " Subcommands: \(subcommands.joined(separator: ", "))."
    return """
      Error: The command line was not understood. It is not repeated here, in case it holds a secret.\(named)
      Usage: \(usageString(for: command))
        See '\(path) --help' for more information.
      """
  }
}

extension AsyncParsableCommand {
  /// `main()`, refusing a command line with ``fullMessage(for:quotingNothingOf:)``.
  public static func mainQuotingNothing() async {
    let arguments = Array(CommandLine.arguments.dropFirst())
    var command: any ParsableCommand
    do {
      command = try await asyncParseAsRoot(arguments)
    } catch {
      refuse(error, parsing: arguments)
    }
    do {
      if var asyncCommand = command as? any AsyncParsableCommand {
        try await asyncCommand.run()
      } else {
        try command.run()
      }
    } catch {
      exit(withError: error)
    }
  }

  /// Help and the version as the parser prints them; any other error on standard error, quoting nothing, with the
  /// parser's exit code.
  private static func refuse(_ error: any Error, parsing arguments: [String]) -> Never {
    guard exitCode(for: error) != .success else { exit(withError: error) }
    FileHandle.standardError.write(Data((fullMessage(for: error, quotingNothingOf: arguments) + "\n").utf8))
    exit(withError: exitCode(for: error))
  }
}

/// Whether the parser's `error` quotes nothing given: a command's own validation, which says only what the command
/// wrote, or a missing value or argument, named from the command's own definitions. The parser's error type is not
/// public, so it is read by reflection; any other shape, as another version of the parser might have, counts as
/// quoting.
private func quotesNothing(_ error: any Error) -> Bool {
  guard let parserError = Mirror(reflecting: error).descendant("parserError"),
    let refusal = Mirror(reflecting: parserError).children.first
  else { return false }
  switch refusal.label {
  case "userValidationError": return refusal.value is ValidationError
  case "noValue", "missingValueForOption": return true
  default: return false
  }
}

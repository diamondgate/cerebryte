import CerebryteTestSupport
import Foundation
import Testing

// The parser's own refusals quote the command line, so a key typed where a command or option was meant would be
// printed back and left in the terminal's scrollback. These run the built `cerebryte-dev` as a real process with a
// stand-in key in each place a refusal would quote it, in each command group. None of them parses, so none writes.

private let key = "sk-test-value"
private let fleet = ["--dir", "/nonexistent"]

/// Command lines refused with the key in them, and the command each refusal names.
private let refused: [(arguments: [String], command: String)] = [
  ([key], "cerebryte-dev"),
  (["--\(key)"], "cerebryte-dev"),
  (["--generate-completion-script", key], "cerebryte-dev"),
  (["fleet", key], "cerebryte-dev fleet"),
  (["roster", key], "cerebryte-dev roster"),
  (["checkpoint", key], "cerebryte-dev checkpoint"),
  (["clock", key], "cerebryte-dev clock"),
  (["relay", key], "cerebryte-dev relay"),
  (["relay", "admission", key], "cerebryte-dev relay admission"),
  (["relay", "admission", "sign"] + fleet + ["--lifetime", key], "cerebryte-dev relay admission sign"),
  (["enrollment", key], "cerebryte-dev enrollment"),
  (
    ["fleet", "set-status"] + fleet + ["--id", "laptop-1", "--status", key],
    "cerebryte-dev fleet set-status"
  ),
  (["enrollment", "token"] + fleet + ["--id", "laptop-1", "--kind", key], "cerebryte-dev enrollment token"),
  (["enrollment", "pending"] + fleet + ["--send=\(key)"], "cerebryte-dev enrollment pending"),
  (
    ["roster", "sign"] + fleet + ["--document", "/nonexistent", "--output", "/nonexistent", key],
    "cerebryte-dev roster sign"
  ),
]

@Test(.timeLimit(.minutes(1)), arguments: refused)
func aRefusedCommandLineIsNotRepeated(arguments: [String], command: String) async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-dev", arguments)
  #expect(ran.status == EX_USAGE, "\(ran.output)")
  #expect(!ran.output.contains(key), "\(ran.output)")
  #expect(ran.output.contains("Usage: \(command)"), "\(ran.output)")
  #expect(ran.output.contains("See '\(command) --help'"), "\(ran.output)")
}

@Test(.timeLimit(.minutes(1)))
func aRefusedCommandLineNamesTheSubcommands() async throws {
  let root = try await LaunchedExecutable.ran("cerebryte-dev", [key])
  #expect(
    root.output.contains("Subcommands: fleet, roster, checkpoint, relay, clock, enrollment."),
    "\(root.output)")
  let group = try await LaunchedExecutable.ran("cerebryte-dev", ["enrollment", key])
  #expect(
    group.output.contains("Subcommands: prekey, random-id, token, pending, approve, deny."), "\(group.output)"
  )
}

/// A command's own refusals, and a missing value or argument, quote nothing, so they are shown as they were.
@Test(.timeLimit(.minutes(1)))
func whatQuotesNothingIsShownAsItWas() async throws {
  let relative = try await LaunchedExecutable.ran(
    "cerebryte-dev", ["enrollment", "pending", "--dir", "relative"])
  #expect(relative.status == EX_USAGE)
  #expect(relative.output.hasPrefix("Error: --dir must be an absolute path."), "\(relative.output)")
  let missing = try await LaunchedExecutable.ran("cerebryte-dev", ["enrollment", "pending"])
  #expect(missing.status == EX_USAGE)
  #expect(
    missing.output.hasPrefix("Error: Missing expected argument '--dir <dir>'"), "\(missing.output)")
}

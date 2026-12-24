import CerebryteTestSupport
import Foundation
import Testing

// The parser's own refusals quote the command line, so a key typed where a command or option was meant would be
// printed back and left in the terminal's scrollback. These run the built `cerebryte-coordinator` as a real process
// with a stand-in key in each place a refusal would quote it. None of them parses, so none starts a coordinator.

private let key = "sk-test-value"
private let state = ["--state-dir", "/nonexistent"]

/// Command lines refused with the key in them, and the command each refusal names.
private let refused: [(arguments: [String], command: String)] = [
  (["preflight", key], "cerebryte-coordinator preflight"),
  (["preflight", "--\(key)"], "cerebryte-coordinator preflight"),
  ([key, "--state-dir", "/nonexistent"], "cerebryte-coordinator"),
  (["--generate-completion-script", key], "cerebryte-coordinator"),
  (["serve"] + state + [key], "cerebryte-coordinator serve"),
  (["serve"] + state + ["--\(key)"], "cerebryte-coordinator serve"),
  (["serve"] + state + ["--port", key], "cerebryte-coordinator serve"),
  (["serve"] + state + ["--metrics-export-node-reports", key], "cerebryte-coordinator serve"),
  (["serve"] + state + ["--metrics-listen", key], "cerebryte-coordinator serve"),
  (
    ["enroll"] + state + ["--bundle", "-", "--node-id", "coordinator-1", "--software-key=\(key)"],
    "cerebryte-coordinator enroll"
  ),
  (["restore-snapshot"] + state + [key], "cerebryte-coordinator restore-snapshot"),
]

@Test(.timeLimit(.minutes(1)), arguments: refused)
func aRefusedCommandLineIsNotRepeated(arguments: [String], command: String) async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-coordinator", arguments)
  #expect(ran.status == EX_USAGE, "\(ran.output)")
  #expect(!ran.output.contains(key), "\(ran.output)")
  #expect(ran.output.contains("Usage: \(command)"), "\(ran.output)")
  #expect(ran.output.contains("See '\(command) --help'"), "\(ran.output)")
}

@Test(.timeLimit(.minutes(1)))
func aRefusedCommandLineNamesTheSubcommands() async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-coordinator", [key, "--state-dir", "/nonexistent"])
  #expect(ran.output.contains("Subcommands: serve, preflight, enroll, restore-snapshot."), "\(ran.output)")
}

/// A command's own refusals, and a missing value or argument, quote nothing, so they are shown as they were.
@Test(.timeLimit(.minutes(1)))
func whatQuotesNothingIsShownAsItWas() async throws {
  let relative = try await LaunchedExecutable.ran(
    "cerebryte-coordinator", ["serve", "--state-dir", "relative"])
  #expect(relative.status == EX_USAGE)
  #expect(relative.output.hasPrefix("Error: --state-dir must be an absolute path."), "\(relative.output)")
  let missing = try await LaunchedExecutable.ran("cerebryte-coordinator", ["serve"])
  #expect(missing.status == EX_USAGE)
  #expect(
    missing.output.hasPrefix("Error: Missing expected argument '--state-dir <state-dir>'"),
    "\(missing.output)")
}

/// A time server that is not a host name or an address is refused by name, quoting nothing, before any program
/// runs.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [["preflight"], ["enroll"] + state + ["--bundle", "-", "--node-id", "n-1"]])
func aTimeServerThatIsNotAHostIsRefusedByName(command: [String]) async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-coordinator", command + ["--time-server=-S"])
  #expect(ran.status == EX_USAGE, "\(ran.output)")
  #expect(ran.output.hasPrefix("Error: --time-server must be a host name or an IP address."), "\(ran.output)")
}

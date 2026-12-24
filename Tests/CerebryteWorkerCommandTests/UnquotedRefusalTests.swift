import CerebryteTestSupport
import Foundation
import Testing

// The parser's own refusals quote the command line, so a key typed where a command or option was meant would be
// printed back and left in the terminal's scrollback. These run the built `cerebryte-worker` as a real process with
// a stand-in key in each place a refusal would quote it. None of them parses, so none starts a worker.

private let key = "sk-test-value"
private let state = ["--state-dir", "/nonexistent"]

/// Command lines refused with the key in them, and the command each refusal names.
private let refused: [(arguments: [String], command: String)] = [
  (["preflight", key], "cerebryte-worker preflight"),
  (["preflight", "--\(key)"], "cerebryte-worker preflight"),
  ([key], "cerebryte-worker"),
  (["--\(key)"], "cerebryte-worker"),
  (["--generate-completion-script", key], "cerebryte-worker"),
  (["run"] + state + [key], "cerebryte-worker run"),
  (["run"] + state + ["--\(key)", "1"], "cerebryte-worker run"),
  (["run"] + state + ["--metrics-scrape-cache-seconds", key], "cerebryte-worker run"),
  (
    ["enroll"] + state + ["--bundle", "-", "--node-id", "worker-1", "--software-key=\(key)"],
    "cerebryte-worker enroll"
  ),
  (
    ["clock-reset"] + state + ["--object", "/nonexistent", key],
    "cerebryte-worker clock-reset"
  ),
]

@Test(.timeLimit(.minutes(1)), arguments: refused)
func aRefusedCommandLineIsNotRepeated(arguments: [String], command: String) async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-worker", arguments)
  #expect(ran.status == EX_USAGE, "\(ran.output)")
  #expect(!ran.output.contains(key), "\(ran.output)")
  #expect(ran.output.contains("Usage: \(command)"), "\(ran.output)")
  #expect(ran.output.contains("See '\(command) --help'"), "\(ran.output)")
}

@Test(.timeLimit(.minutes(1)))
func aRefusedCommandLineNamesTheSubcommands() async throws {
  let ran = try await LaunchedExecutable.ran("cerebryte-worker", [key])
  #expect(ran.output.contains("Subcommands: preflight, enroll, run, clock-reset."), "\(ran.output)")
}

/// A command's own refusals, and a missing value or argument, quote nothing, so they are shown as they were.
@Test(.timeLimit(.minutes(1)))
func whatQuotesNothingIsShownAsItWas() async throws {
  let relative = try await LaunchedExecutable.ran("cerebryte-worker", ["run", "--state-dir", "relative"])
  #expect(relative.status == EX_USAGE)
  #expect(relative.output.hasPrefix("Error: --state-dir must be an absolute path."), "\(relative.output)")
  let missing = try await LaunchedExecutable.ran("cerebryte-worker", ["run"])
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
  let ran = try await LaunchedExecutable.ran("cerebryte-worker", command + ["--time-server=-S"])
  #expect(ran.status == EX_USAGE, "\(ran.output)")
  #expect(ran.output.hasPrefix("Error: --time-server must be a host name or an IP address."), "\(ran.output)")
}

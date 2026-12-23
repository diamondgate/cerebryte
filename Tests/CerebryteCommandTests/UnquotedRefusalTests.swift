import CerebryteTestSupport
import Testing

// The parser's own refusals quote the command line, so a key typed where a command or option was meant would be
// printed back and left in the terminal's scrollback. These run the built `cerebryte` as a real process with a
// stand-in key in each place a refusal would quote it.

private let key = "sk-test-value"
private let jobID = String(repeating: "0", count: 64)

private func run(_ arguments: [String]) async throws -> (status: Int32, output: String) {
  try await LaunchedExecutable.ran("cerebryte", arguments)
}

/// Command lines refused with the key in them, and the command each refusal names.
private let refused: [(arguments: [String], command: String)] = [
  (["credentials", "set", "anthropic", key], "cerebryte"),
  ([key], "cerebryte"),
  (["--\(key)"], "cerebryte"),
  (["-\(key)"], "cerebryte"),
  (["--", key], "cerebryte"),
  (["--generate-completion-script", key], "cerebryte"),
  (["jobs", key], "cerebryte jobs"),
  (["jobs", "--", key], "cerebryte jobs"),
  (["jobs", "--\(key)"], "cerebryte jobs"),
  (["jobs", "--json=\(key)"], "cerebryte jobs"),
  (["jobs", "--verbose=\(key)"], "cerebryte jobs"),
  (["jobs", "--limit", key], "cerebryte jobs"),
  (["jobs", "--state", key], "cerebryte jobs"),
  (["jobs", "--clock-offset-warning-seconds", key], "cerebryte jobs"),
  (["status", jobID, key], "cerebryte status"),
  (["submit", "--retry-safety", key], "cerebryte submit"),
  (["metrics", "--format", key], "cerebryte metrics"),
  (["enroll", "--software-key=\(key)"], "cerebryte enroll"),
  (["tui", "--verbose=\(key)"], "cerebryte tui"),
  (["tui", "credentials", "set", "--json=\(key)"], "cerebryte tui credentials set"),
]

@Test(.timeLimit(.minutes(1)), arguments: refused)
func aRefusedCommandLineIsNotRepeated(arguments: [String], command: String) async throws {
  let ran = try await run(arguments)
  #expect(ran.status == 2, "\(ran.output)")
  #expect(!ran.output.contains(key), "\(ran.output)")
  #expect(ran.output.contains("Usage: \(command)"), "\(ran.output)")
  #expect(ran.output.contains("See '\(command) --help'"), "\(ran.output)")
}

@Test(.timeLimit(.minutes(1)))
func aRefusedCommandLineNamesTheSubcommands() async throws {
  let ran = try await run(["credentials", "set", "anthropic", key])
  #expect(
    ran.output.contains("Subcommands: enroll, whoami, submit, status, jobs, cancel, policy, metrics, tui."),
    "\(ran.output)")
}

/// A command's own refusals, and a missing value or argument, quote nothing, so they are shown as they were.
@Test(.timeLimit(.minutes(1)))
func whatQuotesNothingIsShownAsItWas() async throws {
  let limit = try await run(["jobs", "--limit", "0"])
  #expect(limit.status == 2)
  #expect(
    limit.output.hasPrefix("Error: --limit must be 1 to 100.\nUsage: cerebryte jobs"), "\(limit.output)")
  let missing = try await run(["status"])
  #expect(missing.status == 2)
  #expect(missing.output.hasPrefix("Error: Missing expected argument '<job-id>'"), "\(missing.output)")
  let stray = try await run(["tui", "credentials", "set", "anthropic", key])
  #expect(stray.status == 2)
  #expect(stray.output.hasPrefix("Error: Unexpected arguments, not repeated here."), "\(stray.output)")
  #expect(!stray.output.contains(key), "\(stray.output)")
}

import ArgumentParser
import CerebryteDeviceEnrollment
import Foundation

/// The options every command takes.
struct GlobalOptions: ParsableArguments {
  @Option(
    help: """
      The client's state directory: one fleet's identity key, database (client.sqlite) and trust \
      (fleet-trust.json). Default: $\(StateDirectory.variable), else \(StateDirectory.defaultPath). Must be \
      owned by this user with no group or other permissions, and have no symbolic links in its path.
      """)
  var stateDirectory: String?

  @Option(
    name: .customLong("coordinator"),
    help: ArgumentHelp(
      """
      The coordinator's address: plain HTTP to an IP address and port, such as http://192.0.2.10:23732 or \
      http://[2001:db8::10]:23732. Names, localhost among them, are refused. Default: \
      \(CoordinatorAddress.standard), or for enroll with --bundle, the address the bundle names, and for enroll \
      resumed, the address saved with its request.
      """, valueName: "coordinator"))
  var givenCoordinator: String?

  /// The coordinator's address: the one given, else the default.
  var coordinator: String { givenCoordinator ?? CoordinatorAddress.standard }

  @Flag(help: "Print the API's JSON, unchanged, instead of text.")
  var json = false

  @Flag(help: "Log the client's session and roster events to standard error.")
  var verbose = false

  @Option(
    help: """
      Warn on standard error, at each session opened, when the coordinator's clock is further than this many \
      seconds from this one, 2 to 120. Not used by enroll, which opens no session: see its \
      --clock-offset-limit-seconds.
      """)
  var clockOffsetWarningSeconds: Int64 = 5

  static let clockOffsetWarningRange: ClosedRange<Int64> = 2...120

  @Option(
    help: """
      How many days after it recorded the spec of a job it submitted this client keeps it at least, to judge the \
      job's result by, 1 to 3650. Once that has passed and the job can no longer run, submit prunes the spec, and \
      status of that job reads unverified (job_spec_not_held). Default: $\(JobSpecRetention.variable), else \
      \(JobSpecRetention.defaultDays).
      """)
  var jobSpecRetentionDays: Int64?

  func validate() throws {
    guard Self.clockOffsetWarningRange.contains(clockOffsetWarningSeconds) else {
      throw ValidationError("--clock-offset-warning-seconds must be 2 to 120.")
    }
    if let jobSpecRetentionDays, !JobSpecRetention.range.contains(jobSpecRetentionDays) {
      throw ValidationError("--job-spec-retention-days must be 1 to 3650.")
    }
    do {
      _ = try CoordinatorAddress(coordinator)
    } catch {
      throw ValidationError("\(error)")
    }
    if let stateDirectory, !stateDirectory.hasPrefix("/") {
      throw ValidationError("--state-directory must be an absolute path.")
    }
  }

  var coordinatorAddress: CoordinatorAddress {
    get throws { try CoordinatorAddress(coordinator) }
  }
}

/// Where the client keeps its state (docs/cli.md, "State directory"): the option, else the environment variable,
/// else the default under Application Support. One fleet per directory.
enum StateDirectory {
  static let variable = "CEREBRYTE_STATE_DIRECTORY"
  static let defaultPath = "~/Library/Application Support/cerebryte"

  /// The directory to use; a relative one from the environment variable is refused.
  static func path(option: String?, in environment: Environment) throws(Failure) -> String {
    if let option { return option }
    if let variable = environment.variables[variable], !variable.isEmpty {
      guard variable.hasPrefix("/") else { throw .usage("$\(Self.variable) must be an absolute path") }
      return variable
    }
    return "\(environment.homeDirectory)/Library/Application Support/cerebryte"
  }
}

/// How long after it recorded the spec of a job it submitted the client keeps it at least (docs/cli.md, "Job specs
/// kept"): the option, else the environment variable, else 90 days.
enum JobSpecRetention {
  static let variable = "CEREBRYTE_JOB_SPEC_RETENTION_DAYS"
  static let defaultDays: Int64 = 90
  static let range: ClosedRange<Int64> = 1...3_650

  /// The days to keep specs for; a variable that is not a whole number of days within the range is refused.
  static func days(option: Int64?, in environment: Environment) throws(Failure) -> Int64 {
    if let option { return option }
    guard let variable = environment.variables[variable], !variable.isEmpty else { return defaultDays }
    guard variable.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
      let days = Int64(variable), range.contains(days)
    else {
      throw .usage("$\(Self.variable) must be a whole number of days, 1 to 3650")
    }
    return days
  }
}

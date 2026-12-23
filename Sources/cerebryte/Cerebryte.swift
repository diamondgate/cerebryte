import ArgumentParser
import CerebryteCommandLine
import CerebryteCore
import Foundation
import Logging

/// The process: the command line run in the process's own environment.
@main
enum Main {
  static func main() async {
    exit(await Cerebryte.run(Array(CommandLine.arguments.dropFirst()), in: .standard))
  }
}

struct Cerebryte: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cerebryte",
    abstract: "Operate a Cerebryte fleet from an enrolled operator device.",
    discussion: """
      Every command but enroll opens one encrypted session with the coordinator, sends everything through it, and \
      closes it at exit. Exit codes: 0 done; 1 refused, with the reason on standard error; 2 usage; 3 coordinator \
      unreachable, nothing carried out; 4 the client's own state or trust; 5 outcome unknown, the request may \
      have run (docs/cli.md).
      """,
    version: CerebryteVersion.current,
    subcommands: [
      Enroll.self, Whoami.self, Submit.self, Status.self, Jobs.self, Cancel.self, Policy.self, Metrics.self,
      Tui.self,
    ]
  )

  /// Parses `arguments` and runs the command they name in `environment`; answers the exit status.
  static func run(_ arguments: [String], in environment: Environment) async -> Int32 {
    switch parsed(arguments) {
    case .success(let command as any Command):
      return await command.execute(in: environment).rawValue
    case .success(is Cerebryte):
      environment.terminal.write(helpMessage() + "\n", to: .error)
      return ExitStatus.usage.rawValue
    case .success(let builtIn):
      // `help`: running it asks for the help it names.
      return ended(by: ran(builtIn), parsing: arguments, in: environment)
    case .failure(let error):
      return ended(by: error, parsing: arguments, in: environment)
    }
  }

  private static func parsed(_ arguments: [String]) -> Result<any ParsableCommand, any Error> {
    Result { try parseAsRoot(arguments) }
  }

  private static func ran(_ command: any ParsableCommand) -> any Error {
    var command = command
    do {
      try command.run()
      return CleanExit.message("")
    } catch {
      return error
    }
  }

  /// Help and the version on standard output with 0; any other parse error on standard error as a usage error,
  /// quoting nothing of `arguments`.
  private static func ended(
    by error: any Error, parsing arguments: [String], in environment: Environment
  ) -> Int32 {
    let isHelp = exitCode(for: error) == .success
    let message = fullMessage(for: error, quotingNothingOf: arguments)
    environment.terminal.write(message + "\n", to: isHelp ? .output : .error)
    return isHelp ? ExitStatus.done.rawValue : ExitStatus.usage.rawValue
  }
}

/// A command of the CLI, run in an environment rather than the process's.
protocol Command: ParsableCommand {
  var global: GlobalOptions { get }

  func run(in environment: Environment, logger: Logger) async throws(Failure)
}

extension Command {
  /// Runs the command, reports a failure on standard error, and answers the exit status.
  func execute(in environment: Environment) async -> ExitStatus {
    let terminal = environment.terminal
    let level: Logger.Level = global.verbose ? .info : .warning
    let logger = Logger(label: "cerebryte") { _ in TerminalLogHandler(terminal: terminal, logLevel: level) }
    do throws(Failure) {
      try await run(in: environment, logger: logger)
      return .done
    } catch {
      terminal.write("cerebryte: \(error.message(coordinator: global.coordinator))\n", to: .error)
      return error.status
    }
  }
}

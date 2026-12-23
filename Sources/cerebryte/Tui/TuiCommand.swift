import ArgumentParser
import CerebryteAgent
import CerebryteMetrics
import CerebryteTerminal
import Foundation
import Logging

/// The conversational client, and the credentials it uses.
struct Tui: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "tui",
    abstract: "Ask a model about the fleet, and have it act for you after you approve each change.",
    usage: """
      cerebryte tui [--state-directory <state-directory>] [--coordinator <coordinator>] [--verbose] \
      [--clock-offset-warning-seconds <seconds>]
      cerebryte tui credentials <subcommand>
      """,
    discussion: """
      Needs a terminal. Each tool call opens the state directory and closes it after, as one command does, so \
      other cerebryte commands keep working beside it. Reads tui-models.json (the routes; built-in ones without \
      it), tui-permissions.json (your rules) and writes tui-audit.jsonl, all in the state directory. Type /help \
      in it for its commands. It takes the options every command takes, but not --json.
      """,
    subcommands: [TuiConversation.self, TuiCredentials.self], defaultSubcommand: TuiConversation.self)
}

/// The conversation itself, what `cerebryte tui` runs when it names no subcommand. Whatever else follows `tui` is
/// refused without being repeated back, as after a mistyped subcommand.
struct TuiConversation: Command {
  static let configuration = CommandConfiguration(
    commandName: "conversation", abstract: "The conversation; see cerebryte tui --help.",
    usage: "cerebryte tui [<options>]", shouldDisplay: false)

  static let modelsFileName = "tui-models.json"
  static let journalFileName = "tui-audit.jsonl"

  @OptionGroup var global: GlobalOptions
  @OptionGroup var unrecognized: Unrecognized

  func validate() throws {
    guard !global.json else {
      throw ValidationError("tui takes no --json: it draws on a terminal. The other commands print JSON.")
    }
  }

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    try await converse(in: environment) { (credentials) throws(Failure) -> any ModelProvider in
      guard let transport = environment.modelTransport else {
        throw .local("no_model_transport: there is no way to reach a model provider")
      }
      return AnthropicProvider(credentials: credentials, transport: transport)
    }
  }

  /// The conversation, answered by the provider `makeProvider` gives for the credential chain, until the operator
  /// quits. Tests give it a scripted provider.
  func converse(
    in environment: Environment,
    provider makeProvider: (CredentialChain) throws(Failure) -> any ModelProvider
  ) async throws(Failure) {
    // Checked first, and taken over last: until then Ctrl-C ends the process as it does any command's.
    guard let openTerminal = environment.openTerminal else { throw Self.notATerminal }
    let directory = try StateDirectory.path(option: global.stateDirectory, in: environment)
    let inbox = TuiInbox()
    let level: Logger.Level = global.verbose ? .info : .notice
    let logger = Logger(label: "cerebryte") { _ in NoticeLogHandler(inbox: inbox, logLevel: level) }
    var toolEnvironment = environment
    toolEnvironment.sessionOpened = inbox.sessionOpened
    let invocations = ToolInvocations(
      global: global, environment: toolEnvironment, logger: logger, stderrLines: inbox.notice)
    let signer = try await Self.signer(invocations)
    let credentials = Self.credentials(in: environment, logger: logger)
    let provider = try makeProvider(credentials)
    let files = try await Self.files(in: directory, providers: [provider.id])
    let router: Router
    do throws(RoutingConfigError) {
      router = try Router(config: files.routes, providers: [provider.id: provider])
    } catch {
      throw .local("tui_models_unusable: \(Self.problem(error))")
    }
    let registry = MetricRegistry(
      role: .client, nodeID: nil, startedAt: environment.wallClock.now().timeIntervalSince1970)
    let maker = ConversationMaker(
      system: SystemPrompt.text(
        identity: (deviceID: signer.deviceID, kind: signer.kind), pending: ToolStates.pending()),
      tools: ReadTools.all(invocations) + ChangeTools.all(invocations), router: router,
      approver: TerminalApprover(inbox: inbox, signer: signer), journal: files.journal,
      metrics: AgentMetrics(registry: registry), logger: logger)
    let conversation: Conversation
    do throws(ConversationError) {
      conversation = try maker.make()
    } catch {
      throw .local("tui_unusable: \(error)")
    }
    let commands = SlashCommands(
      conversation: conversation, maker: maker, rulesPath: "\(directory)/\(SlashCommands.rulesFileName)",
      loadedRules: files.rules, loadedContents: files.rulesContents, credentials: credentials)
    if let notice = await commands.applyLoadedFile() { inbox.notice(notice) }
    let device = try Self.terminal(openTerminal)
    let app = TuiApp(
      device: device, inbox: inbox, conversation: conversation, commands: commands, clock: ContinuousClock(),
      clockOffsetWarningSeconds: global.clockOffsetWarningSeconds)
    _ = await app.run()
  }

  private static let notATerminal = Failure.usage(
    "cerebryte tui needs a terminal; use the other cerebryte commands in scripts")

  private static func terminal(
    _ open: @Sendable () throws(TerminalError) -> any TerminalDevice
  ) throws(Failure) -> any TerminalDevice {
    do throws(TerminalError) {
      return try open()
    } catch .notATerminal {
      throw notATerminal
    } catch {
      throw .local("terminal_unusable: \(error)")
    }
  }

  /// The enrolled identity, as whoami reads it: from the state directory, with no session opened.
  private static func signer(_ invocations: ToolInvocations) async throws(Failure) -> OperatorIdentity {
    try await invocations.read { (invocation) async throws(Failure) -> OperatorIdentity in
      let id = invocation.identity.id
      let entry = invocation.roster.held.head.document.identities.first { $0.id == id }
      return OperatorIdentity(kind: entry?.kind.rawValue ?? "unknown", deviceID: id)
    }.get()
  }

  /// What the state directory holds for the tui, refused as the other state files are when it is not as it must be.
  private struct Files: Sendable {
    let routes: RoutingConfig
    let rules: [PermissionRule]
    /// The rules file's bytes as it was loaded; nil when there is none.
    let rulesContents: Data?
    let journal: AuditJournal
  }

  /// - Parameter providers: the names of the providers there are.
  private static func files(in directory: String, providers: Set<String>) async throws(Failure) -> Files {
    try await Blocking.run { () throws(Failure) -> Files in
      let routes: RoutingConfig
      do throws(RoutingConfigError) {
        routes = try RoutingConfig.load(at: "\(directory)/\(modelsFileName)", providers: providers)
      } catch {
        throw .local("tui_models_unusable: \(directory)/\(modelsFileName): \(problem(error))")
      }
      let rules: [PermissionRule]
      let rulesPath = "\(directory)/\(SlashCommands.rulesFileName)"
      let rulesContents = SlashCommands.contents(at: rulesPath)
      do throws(RulesFileError) {
        rules = try RulesFile.load(at: rulesPath)
      } catch {
        throw .local(
          "tui_permissions_unusable: \(directory)/\(SlashCommands.rulesFileName): \(RuleText.describe(error))"
        )
      }
      let journal: AuditJournal
      do throws(AuditJournalError) {
        journal = try AuditJournal(path: "\(directory)/\(journalFileName)")
      } catch {
        throw .local("tui_audit_unusable: \(directory)/\(journalFileName): \(error.rawValue)")
      }
      return Files(routes: routes, rules: rules, rulesContents: rulesContents, journal: journal)
    }
  }

  /// The Keychain, then an `ant` sign-in, then `ANTHROPIC_API_KEY`, passing over any value a provider refused.
  private static func credentials(in environment: Environment, logger: Logger) -> CredentialChain {
    var sources: [any CredentialSource] = []
    if let passwords = environment.genericPasswords, let account = KeychainSource.currentAccount() {
      sources.append(KeychainSource(passwords: passwords, account: account, logger: logger))
    }
    sources.append(AntSource(variables: environment.variables, logger: logger))
    sources.append(EnvironmentCredentialSource(variables: environment.variables))
    return RejectedCredentials(sources, logger: logger).chain
  }

  private static func problem(_ error: RoutingConfigError) -> String {
    switch error {
    case .malformed(let reason): reason
    case .unknownRoute(let name): "no route is named \(RuleText.bounded(name))"
    case .unknownProvider(let name): "no provider is named \(RuleText.bounded(name))"
    case .fallbackCycle(let name):
      "the fallbacks from \(RuleText.bounded(name)) lead back to a route already tried"
    }
  }

}

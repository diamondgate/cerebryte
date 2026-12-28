import ArgumentParser
import CerebryteAgent
import CerebryteMetrics
import CerebryteProtocol
import CerebryteTerminal
import Foundation
import Logging

/// The conversational client, and the credentials it uses.
struct Tui: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "tui",
    abstract: "Ask a model about the fleet, and have it act for you after you approve each change.",
    usage: """
      cerebryte tui [--continue | --resume] [--state-directory <state-directory>] [--coordinator <coordinator>] \
      [--verbose] [--clock-offset-warning-seconds <seconds>]
      cerebryte tui credentials <subcommand>
      """,
    discussion: """
      Needs a terminal. Each tool call opens the state directory and closes it after, as one command does, so \
      other cerebryte commands keep working beside it. Reads tui-models.json (the routes; built-in ones without \
      it), tui-permissions.json (your rules) and tui-settings.json (whether to keep transcripts, and for how many \
      days), and writes tui-audit.jsonl and a transcript of each conversation in transcripts/, all in the state \
      directory. Type /help in it for its commands. It takes the options every command takes, but not --json.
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

  @Flag(name: .customLong("continue"), help: "Go on with the conversation kept last.")
  var continueNewest = false

  @Flag(help: "List the conversations kept last, to go on with one of them with /resume <n>.")
  var resume = false

  @OptionGroup var unrecognized: Unrecognized

  func validate() throws {
    guard !global.json else {
      throw ValidationError("tui takes no --json: it draws on a terminal. The other commands print JSON.")
    }
    guard !(continueNewest && resume) else {
      throw ValidationError("--continue and --resume cannot be used together: use one.")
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
  /// quits. Tests give it a scripted provider, and may stand in for how the audit journal closes its file.
  func converse(
    in environment: Environment, closeJournal: @escaping AuditJournal.Close = AuditJournal.closeFile,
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
    let registry = MetricRegistry(
      role: .client, nodeID: nil, startedAt: environment.wallClock.now().timeIntervalSince1970)
    let credentials = Self.credentials(in: environment, logger: logger, registry: registry)
    let provider = try makeProvider(credentials)
    let files = try await Self.files(
      in: directory, providers: [provider.id], logger: logger, closeJournal: closeJournal)
    let router: Router
    do throws(RoutingConfigError) {
      router = try Router(config: files.routes, providers: [provider.id: provider])
    } catch {
      throw .local("tui_models_unusable: \(Self.problem(error))")
    }
    let maker = ConversationMaker(
      system: SystemPrompt.text(
        identity: (deviceID: signer.deviceID, kind: signer.kind), pending: ToolStates.pending()),
      tools: ReadTools.all(invocations) + ChangeTools.all(invocations), router: router,
      approver: TerminalApprover(inbox: inbox, signer: signer), journal: files.journal,
      metrics: AgentMetrics(registry: registry), logger: logger)
    let keeper = try await Self.keeper(
      in: directory, settings: files.settings, clock: environment.wallClock, maker: maker, logger: logger)
    guard keeper != nil || !(continueNewest || resume) else { throw .usage(SlashCommands.transcriptsOff) }
    let opened: OpenedConversation
    do throws(ConversationError) {
      if let keeper, continueNewest {
        opened = try await keeper.resumeNewest()
      } else if let keeper {
        opened = try await keeper.start()
      } else {
        opened = OpenedConversation(conversation: try maker.make())
      }
    } catch {
      throw .local("tui_unusable: \(error)")
    }
    let commands = SlashCommands(
      conversation: opened.conversation, maker: maker,
      rulesPath: "\(directory)/\(SlashCommands.rulesFileName)", loadedRules: files.rules,
      loadedContents: files.rulesContents, credentials: credentials, keeper: keeper)
    if let notice = await commands.applyLoadedFile() { inbox.notice(notice) }
    opened.notices.forEach(inbox.notice)
    if resume { await commands.resumableListing().forEach(inbox.notice) }
    let device = try Self.terminal(openTerminal)
    let app = TuiApp(
      device: device, inbox: inbox, conversation: opened.conversation, commands: commands,
      clock: ContinuousClock(), clockOffsetWarningSeconds: global.clockOffsetWarningSeconds, keeper: keeper,
      input: opened.input)
    _ = await app.run()
  }

  /// Prunes the transcripts past their retention period, and gives what keeps the conversations; nil when the
  /// settings turn transcripts off.
  private static func keeper(
    in directory: String, settings: TuiSettings, clock: any WallClock, maker: ConversationMaker,
    logger: Logger
  ) async throws(Failure) -> ConversationKeeper? {
    let store = TranscriptStore(stateDirectory: directory, settings: settings, clock: clock, logger: logger)
    let pruned = await Blocking.run { store.prune(now: clock.now()) }
    if pruned > 0 { logger.info("tui_transcripts_pruned", metadata: ["count": "\(pruned)"]) }
    return settings.transcripts == .keep ? ConversationKeeper(store: store, maker: maker) : nil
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
    let settings: TuiSettings
  }

  /// - Parameter providers: the names of the providers there are.
  private static func files(
    in directory: String, providers: Set<String>, logger: Logger, closeJournal: @escaping AuditJournal.Close
  ) async throws(Failure) -> Files {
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
        journal = try AuditJournal(
          path: "\(directory)/\(journalFileName)", logger: logger, close: closeJournal)
      } catch {
        throw .local("tui_audit_unusable: \(directory)/\(journalFileName): \(error.rawValue)")
      }
      let settings: TuiSettings
      do throws(TuiSettingsError) {
        settings = try TuiSettings.load(at: "\(directory)/\(TuiSettings.fileName)")
      } catch {
        let reason =
          switch error {
          case .unsafeFile(let reason), .malformed(let reason): reason
          }
        throw .local("tui_settings_unusable: \(directory)/\(TuiSettings.fileName): \(reason)")
      }
      return Files(
        routes: routes, rules: rules, rulesContents: rulesContents, journal: journal, settings: settings)
    }
  }

  /// The Keychain, then an `ant` sign-in, then `ANTHROPIC_API_KEY`, passing over any value a provider refused.
  /// The client's credential chain, whose `ant` counts its events in `registry`.
  static func credentials(
    in environment: Environment, logger: Logger, registry: MetricRegistry
  ) -> CredentialChain {
    var sources: [any CredentialSource] = []
    if let passwords = environment.genericPasswords, let account = KeychainSource.currentAccount() {
      sources.append(KeychainSource(passwords: passwords, account: account, logger: logger))
    }
    sources.append(
      AntSource(
        variables: environment.variables, logger: logger,
        counted: { registry.increment(MetricCatalog.tuiAntEventsTotal, labels: [LabelValue($0)]) }))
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

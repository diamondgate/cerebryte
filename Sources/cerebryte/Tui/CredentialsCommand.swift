import ArgumentParser
import CerebryteAgent
import Darwin
import Foundation
import Logging

/// The conversational client. For now only its credentials; the conversation itself comes next.
struct Tui: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "tui",
    abstract: "Ask a model about the fleet, and have it act for you after you approve each change.",
    subcommands: [TuiCredentials.self, UnknownSubcommand.self], defaultSubcommand: UnknownSubcommand.self)
}

struct TuiCredentials: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "credentials",
    abstract: "Keep a model provider's key in the login keychain, or remove it.",
    discussion: """
      The tui takes the provider's credential from the first of these that has one: the login keychain, an `ant` \
      sign-in, then $ANTHROPIC_API_KEY. After each rebuild of an unsigned build, macOS asks again to allow access \
      to the keychain item; refusing moves on to the next.
      """,
    subcommands: [SetCredential.self, UnsetCredential.self, UnknownSubcommand.self],
    defaultSubcommand: UnknownSubcommand.self)
}

/// What follows a command that names none of its subcommands, such as a mistyped one, refused without being
/// repeated back.
struct UnknownSubcommand: ParsableCommand {
  static let configuration = CommandConfiguration(commandName: "unknown-subcommand", shouldDisplay: false)

  @OptionGroup var unrecognized: Unrecognized

  func validate() throws {
    throw ValidationError("Name one of the subcommands; --help lists them.")
  }
}

/// Whatever a command does not take, refused without being repeated back, since an operator may have typed a key
/// there: after a mistyped subcommand, for one.
struct Unrecognized: ParsableArguments {
  @Argument(parsing: .allUnrecognized, help: .private)
  var arguments: [String] = []

  func validate() throws {
    guard arguments.isEmpty else {
      throw ValidationError(
        "Unexpected arguments, not repeated here. A key is read from a prompt that does not echo, never from the "
          + "command line.")
    }
  }
}

/// The provider a credentials command names. Nothing given on the command line is ever repeated back, since an
/// operator may have typed a key there.
struct ProviderChoice: ParsableArguments {
  static let providers = ["anthropic"]

  @Argument(help: "The model provider: anthropic.")
  var provider: String

  @OptionGroup var unrecognized: Unrecognized

  func validate() throws {
    guard Self.providers.contains(provider) else {
      throw ValidationError("Unknown provider; the providers are: \(Self.providers.joined(separator: ", ")).")
    }
  }
}

struct SetCredential: Command {
  static let configuration = CommandConfiguration(
    commandName: "set",
    abstract: "Store a provider's key in the login keychain, read from a prompt that does not echo.",
    discussion: "Needs a terminal. A key there already is replaced.")

  @OptionGroup var choice: ProviderChoice
  @OptionGroup var global: GlobalOptions

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    let (passwords, account) = try TuiCredentials.keychain(in: environment)
    guard let readSecret = environment.readSecret else { throw TuiCredentials.noTerminal }
    let prompt = "\(choice.provider) API key (not shown): "
    // Read, checked and written in one call, so the key never leaves it.
    try await Blocking.run { () throws(Failure) in
      try Self.store(reading: { readSecret(prompt) }, in: passwords, account: account)
    }
    environment.terminal.write(
      "\(choice.provider): key stored in the login keychain, service \(KeychainSource.service)\n", to: .output
    )
  }
}

extension SetCredential {
  /// The key `read` gives is held only here, so that clearing it clears its one buffer. Clearing is best effort all
  /// the same: the `String` it is checked as, the `Credential` that checks it and any copy the keychain makes
  /// cannot be cleared from Swift.
  private static func store(
    reading read: () -> Data?, in passwords: any GenericPasswords, account: String
  ) throws(Failure) {
    guard var typed = read() else { throw TuiCredentials.noTerminal }
    defer { typed.resetBytes(in: 0..<typed.count) }
    do {
      // The same rule the credential is held to when it is read back.
      _ = try Credential(kind: .apiKey(String(decoding: typed, as: UTF8.self)), source: "prompt")
    } catch {
      throw .local("invalid_key: a key is 1 to 4096 visible ASCII characters; nothing was stored")
    }
    do throws(KeychainFailure) {
      try passwords.write(typed, service: KeychainSource.service, account: account)
    } catch {
      throw .local("\(error); nothing was stored")
    }
  }
}

struct UnsetCredential: Command {
  static let configuration = CommandConfiguration(
    commandName: "unset", abstract: "Remove a provider's key from the login keychain.")

  @OptionGroup var choice: ProviderChoice
  @OptionGroup var global: GlobalOptions

  func run(in environment: Environment, logger: Logger) async throws(Failure) {
    let (passwords, account) = try TuiCredentials.keychain(in: environment)
    do throws(KeychainFailure) {
      try await Blocking.run { () throws(KeychainFailure) in
        try passwords.delete(service: KeychainSource.service, account: account)
      }
    } catch {
      throw .local("\(error)")
    }
    environment.terminal.write("\(choice.provider): no key in the login keychain\n", to: .output)
  }
}

extension TuiCredentials {
  static let noTerminal = Failure.local(
    "no_terminal: the key is read from the terminal, which could not be opened")

  /// The keychain and the account this user's items are kept under.
  static func keychain(in environment: Environment) throws(Failure) -> (any GenericPasswords, String) {
    guard let passwords = environment.genericPasswords else {
      throw .local("keychain_unavailable: there is no keychain to keep the key in")
    }
    guard let account = KeychainSource.currentAccount() else {
      throw .local("no_account: this user is not in the user database")
    }
    return (passwords, account)
  }

  /// Reads a line from the terminal without echoing it, never from standard input: nil without a terminal. The
  /// buffer is cleared before it is let go. One byte longer than a key may be, so that a longer one is refused
  /// rather than cut short.
  @Sendable static func readSecret(prompt: String) -> Data? {
    var buffer = [CChar](repeating: 0, count: 4096 + 2)
    defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
    guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else { return nil }
    let length = strlen(buffer)
    return Data(bytes: buffer, count: length)
  }
}

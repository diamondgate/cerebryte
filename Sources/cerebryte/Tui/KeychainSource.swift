import CerebryteAgent
import Darwin
import Foundation
import Logging
import Security
import Synchronization

/// Why a keychain call failed: its status, and never the value it held or was given.
struct KeychainFailure: Error, Equatable, CustomStringConvertible {
  let status: OSStatus
  /// For a write: the item there was had been deleted when the new one could not be added.
  var removedPrevious = false

  var description: String { "keychain_failed: OSStatus \(status)" }
}

/// Generic-password items, by service and account.
protocol GenericPasswords: Sendable {
  /// The item's value; `nil` when there is none.
  func read(service: String, account: String) throws(KeychainFailure) -> Data?
  /// Stores `value`, in place of any value there. A failure says whether that value was removed all the same.
  func write(_ value: Data, service: String, account: String) throws(KeychainFailure)
  /// Removes the item; there being none is not a failure.
  func delete(service: String, account: String) throws(KeychainFailure)
}

/// The login keychain, the file-based one. Its access list ties an item to the binary, so macOS asks the operator
/// again after each rebuild of an unsigned build. Not the data-protection keychain, which needs a signed build with
/// a keychain entitlement. No keychain is named, so items go to the default one, the login keychain unless the
/// operator changed it: the first version's choice.
struct LoginKeychain: GenericPasswords {
  func read(service: String, account: String) throws(KeychainFailure) -> Data? {
    var query = Self.query(service: service, account: account)
    query[kSecReturnData] = true
    query[kSecMatchLimit] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    guard let value = item as? Data else { throw KeychainFailure(status: errSecInternalError) }
    return value
  }

  func write(_ value: Data, service: String, account: String) throws(KeychainFailure) {
    let query = Self.query(service: service, account: account)
    var item = query
    item[kSecValueData] = value
    try Self.replace(
      deleting: { SecItemDelete(query as CFDictionary) }, adding: { SecItemAdd(item as CFDictionary, nil) })
  }

  /// Deletes the item there is, if any, and then adds the new one, so that the item stored always has a new access
  /// list, made for this binary: an update would keep the old item's, which can trust an earlier build. Between the
  /// two there is no item; an add that fails then leaves none, and throws its status.
  static func replace(deleting: () -> OSStatus, adding: () -> OSStatus) throws(KeychainFailure) {
    let deleted = deleting()
    guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
      throw KeychainFailure(status: deleted)
    }
    let added = adding()
    guard added == errSecSuccess else {
      throw KeychainFailure(status: added, removedPrevious: deleted == errSecSuccess)
    }
  }

  func delete(service: String, account: String) throws(KeychainFailure) {
    let status = SecItemDelete(Self.query(service: service, account: account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw KeychainFailure(status: status)
    }
  }

  private static func query(service: String, account: String) -> [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
      kSecUseDataProtectionKeychain: false,
    ]
  }
}

/// The `anthropic` provider's API key, kept in the login keychain by `cerebryte tui credentials set anthropic`.
/// It is read anew for each request and kept nowhere else.
struct KeychainSource: CredentialSource {
  static let service = "cerebryte.provider.anthropic"
  private static let sourceName = "keychain"
  let name = sourceName

  private let passwords: any GenericPasswords
  private let account: String
  private let logger: Logger
  private let refusalLogged = LoggedOnce()

  init(passwords: any GenericPasswords, account: String, logger: Logger) {
    self.passwords = passwords
    self.account = account
    self.logger = logger
  }

  /// The account items are kept under: this user's name, from the user database, not the environment.
  static func currentAccount() -> String? {
    guard let entry = getpwuid(geteuid()), let name = entry.pointee.pw_name else { return nil }
    return String(cString: name)
  }

  /// `nil` when no item is stored, and when the operator refused the prompt to allow access, so that the chain
  /// moves on to the next source. Any other keychain failure is a throw that holds only its status.
  func credential(for provider: String) async throws -> Credential? {
    guard provider == "anthropic" else { return nil }
    let stored: Data?
    do throws(KeychainFailure) {
      let (passwords, account) = (passwords, account)
      // It waits while macOS asks the operator to allow access.
      stored = try await Blocking.run { () throws(KeychainFailure) in
        try passwords.read(service: Self.service, account: account)
      }
    } catch {
      guard error.status == errSecUserCanceled || error.status == errSecAuthFailed else { throw error }
      if refusalLogged.first() {
        logger.warning("tui_keychain_access_refused", metadata: ["status": "\(error.status)"])
      }
      return nil
    }
    guard let stored else { return nil }
    return try Credential(kind: .apiKey(String(decoding: stored, as: UTF8.self)), source: name)
  }

  /// Nothing is kept: the next request reads the item again.
  func invalidate(for provider: String) async {}
}

/// True the first time it is asked, and never again.
private final class LoggedOnce: Sendable {
  private let done = Atomic(false)

  func first() -> Bool { !done.exchange(true, ordering: .relaxed) }
}

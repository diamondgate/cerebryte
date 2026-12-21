import CerebryteStorage
import Crypto
import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Why the scrape token file was refused. Nothing listens until it is usable.
public enum ScrapeTokenError: Error, Equatable, CustomStringConvertible {
  /// The file or its directory is not owner-only: another user owns it, group or others have any permission on
  /// it, it is not a regular file, a symbolic link is in its path, or it could not be read or written.
  case unusable(StorageError)
  /// The file does not hold exactly 64 lowercase hex characters.
  case malformed(path: String)

  public var description: String {
    switch self {
    case .unusable(let error): "the scrape token file is refused: \(error)"
    case .malformed(let path):
      "the scrape token file \(path) does not hold 64 lowercase hex characters; remove it and start again to "
        + "make a new one"
    }
  }
}

/// The scrape token: 32 random bytes, written as 64 lowercase hex characters to `metrics-scrape-token` in the
/// process's state directory, mode 0600, the first time the listener starts, and kept after. A scraper sends it as a
/// bearer credential; whoever can read the file can read the metrics, so it is a secret on disk like the node key:
/// never logged, never in a repository.
public struct ScrapeToken: Sendable {
  public static let fileName = "metrics-scrape-token"
  static let characterCount = 64

  /// A key of this process's own, made at load. A presented credential is compared with the token as two MACs under
  /// it, in constant time, so the time a refusal takes tells nothing of how much of it was right.
  private let key: SymmetricKey
  private let expected: HashedAuthenticationCode<SHA256>

  /// `text` must be the file's form of a token: 64 lowercase hex characters.
  init?(text: String) {
    guard text.utf8.count == Self.characterCount,
      text.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
    else { return nil }
    key = SymmetricKey(size: .bits256)
    expected = HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key)
  }

  /// Whether `presented` is the token, compared in constant time whatever its length or content.
  public func accepts(_ presented: some StringProtocol) -> Bool {
    HMAC<SHA256>.isValidAuthenticationCode(expected, authenticating: Data(presented.utf8), using: key)
  }

  public static func path(inStateDirectory directory: String) -> String { "\(directory)/\(fileName)" }

  /// The token of the state directory `directory`, made the first time. The directory must be owner-only; an
  /// existing file is loaded as it is and never replaced, and one that is not owner-only or not a token is refused.
  public static func loadOrCreate(inStateDirectory directory: String) throws(ScrapeTokenError) -> ScrapeToken
  {
    do {
      try OwnerOnlyPath.checkDirectory(directory)
    } catch {
      throw .unusable(error)
    }
    let path = path(inStateDirectory: directory)
    do {
      return try load(at: path)
    } catch .unusable(.io(_, errno: ENOENT)) {
      return try create(at: path)
    }
  }

  /// The token in the file at `path`, refused unless it is owner-only and holds a token.
  static func load(at path: String) throws(ScrapeTokenError) -> ScrapeToken {
    guard let contents = try contents(of: path),
      let token = ScrapeToken(text: String(decoding: contents, as: UTF8.self))
    else { throw .malformed(path: path) }
    return token
  }

  /// The file's bytes; nil when it holds more than a token's. One return per branch: no `let` assigned in a `do`
  /// with a typed `catch`, which a Swift 6.3 optimizer pass crashes on.
  private static func contents(of path: String) throws(ScrapeTokenError) -> Data? {
    do {
      return try OwnerOnlyPath.contents(of: path, limit: characterCount)
    } catch {
      throw .unusable(error)
    }
  }

  /// Writes a new token to `path`, whole or not at all; one another process wrote first is loaded instead.
  private static func create(at path: String) throws(ScrapeTokenError) -> ScrapeToken {
    let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    let text = bytes.map { String(format: "%02x", $0) }.joined()
    do {
      try OwnerOnlyPath.writeNew(path, contents: Data(text.utf8))
    } catch .io(_, errno: EEXIST) {
      return try load(at: path)
    } catch {
      throw .unusable(error)
    }
    return try load(at: path)
  }
}

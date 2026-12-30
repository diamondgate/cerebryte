import Foundation

/// A response whose body is read as it arrives, one line at a time.
public struct HTTPStreamResponse: Sendable {
  public var status: Int
  /// Header names are lowercased.
  public var headers: [String: String]
  /// The body's lines, terminators removed, the empty ones included.
  public var lines: AsyncThrowingStream<String, any Error>

  public init(status: Int, headers: [String: String], lines: AsyncThrowingStream<String, any Error>) {
    self.status = status
    self.headers = headers
    self.lines = lines
  }
}

/// Sends a request to a model's API.
///
/// A transport throws ``ProviderError/unreachable`` when no response arrived, which is tried again, and
/// `CancellationError` when its task was canceled. Anything else it throws is final, ``FinalProviderError``
/// among them, and ``ProviderError/outcomeUnknown`` for a request that may have started, which no route sends
/// again. Its errors never hold the request's headers.
///
/// A provider asks for another credential only after an HTTP 401: a response with that status, or a
/// ``FinalProviderError`` whose `status` is 401, such as a refused 401 challenge. No other failure, a 403 or a
/// thrown ``ProviderError/unauthorized`` included, replaces the credential.
public protocol ModelTransport: Sendable {
  func send(_ request: HTTPRequestParts) async throws -> HTTPStreamResponse
}

/// A transport's failure that sending again cannot cure, such as an unreachable API that asked for a credential
/// it is never given. The request ends with `error` at once.
public struct FinalProviderError: Error, Equatable {
  public var error: ProviderError
  /// The HTTP status of the response that ended the request, when one did. A 401 says that the API refused the
  /// credential, which a provider may then replace.
  public var status: Int?

  public init(_ error: ProviderError, status: Int? = nil) {
    self.error = error
    self.status = status
  }
}

/// The API answered 401, to this request or, before it was sent again, to another: it refused the request's
/// credential. Only a provider sees this, and it reports ``ProviderError/unauthorized`` unless another credential
/// answers.
struct CredentialRefused: Error, Equatable {}

/// How often, and after how long, a failed request is sent again. The rules are those the API documents in
/// "Retries" (https://platform.claude.com/docs/en/api/errors, retrieved 2026-12-21).
public struct RetryPolicy: Sendable {
  /// Sends in all, the first one included.
  public var attempts = 3
  public var baseDelay: Duration = .seconds(1)
  public var maximumDelay: Duration = .seconds(30)
  /// A number from 0 to 1 for each backoff delay, which takes up to a quarter off it so that clients do not
  /// all come back at once. Any other value takes nothing off.
  public var jitter: @Sendable () -> Double = { Double.random(in: 0..<1) }

  public init() {}

  /// How long to wait after the failed send numbered `attempt`, counted from 1. A `retry-after` in seconds
  /// wins; without one the delay doubles from the base delay. Either is cut to the maximum, but a request whose
  /// `retry-after` is longer than that is not sent again: retrying before the server said would fail anyway.
  public func delay(attempt: Int, retryAfter: String?) -> Duration {
    if let seconds = retryAfter.flatMap(Double.init), seconds.isFinite, seconds >= 0 {
      return seconds >= maximumDelay.inSeconds ? maximumDelay : min(.seconds(seconds), maximumDelay)
    }
    var delay = max(baseDelay, .zero)
    var doublings = max(attempt, 1) - 1
    while doublings > 0, delay > .zero, delay < maximumDelay {
      delay *= 2
      doublings -= 1
    }
    let random = jitter()
    return min(delay, maximumDelay) * (1 - 0.25 * ((0...1).contains(random) ? random : 0))
  }
}

/// The error a response's status and body stand for; nil when it succeeded. Statuses and error types are those
/// of https://platform.claude.com/docs/en/api/errors (retrieved 2026-12-21).
public func classify(status: Int, body: String) -> ProviderError? {
  let error = APIErrorBody(body)
  switch status {
  case 200..<300: return nil
  case 401, 403: return .unauthorized
  case 429: return .rateLimited
  // A proxy on the way that wants a credential, which is never offered to one.
  case 407: return .unreachable
  case 529: return .overloaded
  case _ where error?.type == "overloaded_error": return .overloaded
  case 500..<600: return .unreachable
  case 400..<500: return .badRequest(error?.message ?? "HTTP status \(status)")
  // A redirect, which is never followed, or a status the API does not use.
  default: return .unreachable
  }
}

/// The `error` object of an error response, which the API documents as `{"type": "error", "error": {"type",
/// "message"}}`.
private struct APIErrorBody {
  var type: String?
  /// Bounded, and nil when empty. Text from outside: it may be shown, never logged.
  var message: String?
  var code: String?

  init?(_ body: String) {
    let data = Data(body.utf8)
    guard (try? DuplicateKeyScan.check(data)) != nil,
      let value = try? JSONDecoder().decode(JSONValue.self, from: data),
      case .object(let error) = value["error"]
    else { return nil }
    if case .string(let type) = error["type"] { self.type = type }
    if case .string(let message) = error["message"], !message.isEmpty { self.message = message.bounded }
    if case .string(let code) = error["details"]?["error_code"] { self.code = code }
  }
}

extension RetryPolicy {
  /// The successful response to `request`, sent again while it fails in a way the API says may pass. Retries
  /// end here: once this returns, nothing of the response's body has been read, and nothing is sent again.
  /// Throws ``CredentialRefused`` for a 401, which is never sent again, even when the request was canceled
  /// meanwhile, and before any send once `isRefused` says that the credential was refused meanwhile.
  func response(
    to request: HTTPRequestParts, over transport: any ModelTransport, sleeper: any Clock<Duration>,
    isRefused: () -> Bool = { false }
  ) async throws -> HTTPStreamResponse {
    var attempt = 1
    while true {
      try Task.checkCancellation()
      guard !isRefused() else { throw CredentialRefused() }
      let failure: ProviderError
      let retryAfter: String?
      let isRetryable: Bool
      do {
        let response = try await transport.send(request)
        let body = (200..<300).contains(response.status) ? "" : await response.errorBody()
        // Before the check for a cancel, so that a refusal is reported to a canceled request too.
        if response.status == 401 { throw CredentialRefused() }
        try Task.checkCancellation()
        guard let error = classify(status: response.status, body: body) else { return response }
        failure = error
        retryAfter = response.headers["retry-after"]
        // A refused credential fails again however often it is sent, whatever `x-should-retry` says.
        isRetryable =
          error != .unauthorized
          && Self.isRetryable(status: response.status, headers: response.headers, body: body)
      } catch ProviderError.unreachable {
        (failure, retryAfter, isRetryable) = (.unreachable, nil, true)
      } catch let final as FinalProviderError {
        if final.status == 401 { throw CredentialRefused() }
        throw final.error
      }
      guard isRetryable, attempt < attempts, !isBeyondMaximum(retryAfter) else { throw failure }
      try await sleeper.sleep(for: delay(attempt: attempt, retryAfter: retryAfter))
      attempt += 1
    }
  }

  /// Whether `retry-after` asks for a longer wait than the maximum, an endless one included.
  private func isBeyondMaximum(_ retryAfter: String?) -> Bool {
    guard let seconds = retryAfter.flatMap(Double.init), seconds > 0 else { return false }
    return !seconds.isFinite || seconds > maximumDelay.inSeconds
  }

  /// `x-should-retry` decides when it is sent. Otherwise the statuses the docs' SDKs retry are retried, except
  /// a spend cap's 429, which the rate-limits page says keeps failing until access resumes.
  private static func isRetryable(status: Int, headers: [String: String], body: String) -> Bool {
    switch headers["x-should-retry"]?.lowercased() {
    case "true": return true
    case "false": return false
    default: break
    }
    if status == 429, APIErrorBody(body)?.code == "enforced_spend_limit_reached" { return false }
    return [408, 409, 429].contains(status) || status >= 500
  }
}

extension HTTPStreamResponse {
  /// The most of an error response's body that is read.
  static let maxErrorBodyBytes = 64 << 10

  /// An error response's body; empty when it is longer than the bound or could not be read.
  func errorBody() async -> String {
    var body: [String] = []
    var bytes = 0
    do {
      for try await line in lines {
        // One more for the line feed that joins it to the next.
        bytes += line.utf8.count + 1
        guard bytes <= Self.maxErrorBodyBytes else { return "" }
        body.append(line)
      }
    } catch {
      return ""
    }
    return body.joined(separator: "\n")
  }

  /// Reads a successful response's body as a Messages API stream, passing on its events up to its stop. A
  /// body that ends before its `message_stop` throws ``ProviderError/streamEnded``, as does one that cannot be
  /// read to its end.
  func readEvents(_ yield: (ModelEvent) -> Void) async throws {
    var parser = ServerSentEventParser()
    var assembler = AnthropicStreamAssembler()
    do {
      for try await line in lines {
        guard let event = try parser.feed(line) else { continue }
        for modelEvent in try assembler.take(event) {
          yield(modelEvent)
          if case .stop = modelEvent { return }
        }
      }
    } catch let error as ProviderError {
      throw error
    } catch let error as CancellationError {
      throw error
    } catch {
      try Task.checkCancellation()
      throw ProviderError.streamEnded
    }
    // A canceled read ends its lines without an error.
    try Task.checkCancellation()
    throw ProviderError.streamEnded
  }
}

/// Splits a stream's bytes into lines as `ServerSentEventParser.feed` takes them. A carriage return, a line
/// feed, or the two in that order end a line; one byte order mark is stripped from the start. The bytes are
/// from the network, so a line is bounded while it is read, and must be UTF-8.
package struct LineSplitter {
  private static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]
  private static let lineFeed = UInt8(ascii: "\n")
  private static let carriageReturn = UInt8(ascii: "\r")

  let maxLineBytes: Int
  private var line: [UInt8] = []
  private var isFirstLine = true
  private var followsCarriageReturn = false

  package init(maxLineBytes: Int = ServerSentEventParser.maxBytes) {
    self.maxLineBytes = maxLineBytes
  }

  /// Takes the next byte, and returns the line it ends.
  package mutating func take(_ byte: UInt8) throws(ProviderError) -> String? {
    let isSecondHalfOfPair = followsCarriageReturn && byte == Self.lineFeed
    followsCarriageReturn = byte == Self.carriageReturn
    switch byte {
    case _ where isSecondHalfOfPair: return nil
    case Self.lineFeed, Self.carriageReturn: return try endLine()
    default:
      guard line.count < maxLineBytes else { throw .malformedStream("line too long") }
      line.append(byte)
      if isFirstLine, line == Self.byteOrderMark {
        line.removeAll()
        isFirstLine = false
      }
      return nil
    }
  }

  /// The last line, when the stream ended without a terminator after it.
  package mutating func finish() throws(ProviderError) -> String? {
    line.isEmpty ? nil : try endLine()
  }

  private mutating func endLine() throws(ProviderError) -> String {
    guard let text = String(validating: line, as: UTF8.self) else { throw .malformedStream("invalid UTF-8") }
    line.removeAll()
    isFirstLine = false
    return text
  }
}

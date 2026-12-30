import CerebryteProtocol
import Foundation

/// The signed objects of the job protocol (docs/spec/job-spec.md): what the coordinator and the worker both apply
/// to them.
public enum JobObjects {
  /// The identity kinds that may sign job specs and cancels.
  public static let submitterKinds: Set<IdentityKind> = [.operatorDevice, .clientDevice, .agent]

  /// Longest lifetime accepted per object type.
  public static let maximumLifetimes: [ObjectType: Int64] = [
    .jobSpec: VerifierPolicy.defaultMaximumLifetime,
    .jobCancel: 300,
    .jobClaim: 120,
    .attemptStart: 120,
    .heartbeat: 120,
    .attemptResult: 600,
    .nodeMetrics: 120,
    .schedulingTuning: 300,
  ]

  /// How often workers send heartbeats, in seconds (docs/failure-and-retries.md). The coordinator's node
  /// liveness ranges are set from it.
  public static let heartbeatInterval: Int64 = 15

  /// The longest a heartbeat stays fresh after it is signed: its longest lifetime, then the clock tolerance past its
  /// expiry. A frame of a session that opened no later than this after its session's previous frame was sealed no
  /// earlier than this ago, so it is as recent evidence of its peer as any heartbeat the coordinator takes.
  public static let heartbeatFreshness = Duration.seconds(
    (JobObjects.maximumLifetimes[.heartbeat] ?? 0) + SignedObjectVerifier.clockTolerance)

  /// Audience each object type must carry: job specs and cancels address the workers that act on them;
  /// the rest address the coordinator.
  public static func audience(for type: ObjectType) -> String {
    type == .jobSpec || type == .jobCancel ? "workers" : "coordinator"
  }
}

/// Why a job object's body breaks a rule of docs/spec/job-spec.md after it decoded. ``reason`` is stable.
public enum JobBodyError: Error, Equatable, Sendable {
  /// A value is out of range or not a token; the detail names the field.
  case invalidBody(String)
  /// `urgent`, which only a job class may assign.
  case bandNotAllowed

  public var reason: String {
    switch self {
    case .invalidBody: "invalid_body"
    case .bandNotAllowed: "band_not_allowed"
    }
  }

  public var detail: String? {
    switch self {
    case .invalidBody(let detail): detail
    case .bandNotAllowed: nil
    }
  }
}

extension Data {
  /// A job id: the lowercase hex of a job spec's content hash.
  package var lowercaseHex: String { map { String(format: "%02x", $0) }.joined() }

  /// Exactly `count` bytes of lowercase hex, or nil.
  package init?(lowercaseHex text: String, count: Int) {
    let digits = Array(text.utf8)
    guard digits.count == count * 2 else { return nil }
    var bytes = Data(capacity: count)
    for index in stride(from: 0, to: digits.count, by: 2) {
      guard let high = Self.nibble(digits[index]), let low = Self.nibble(digits[index + 1]) else {
        return nil
      }
      bytes.append(high << 4 | low)
    }
    self = bytes
  }

  private static func nibble(_ digit: UInt8) -> UInt8? {
    switch digit {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
    default: nil
    }
  }
}

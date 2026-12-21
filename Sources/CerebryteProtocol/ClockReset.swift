import Foundation

/// Why a `clock-reset` was refused before any node looked at it. ``reason`` is a stable string suitable as a
/// metric label.
public enum ClockResetRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// The current roster was accepted under the other trust mode.
  case trustModeMismatch
  /// Production: not a vault node's identity signature with a console's presence signature, as a roster is
  /// signed. Development: not the development key alone.
  case signersNotAuthorized
  /// The body is not strict I-JSON for a reset.
  case body(StrictJSONBodyError)
  /// A member of the body breaks its rule: `node_id` is no token, `replaces_high_water` is outside 0 to 2^53 - 1,
  /// or `reason` is not 1 to 256 printable ASCII characters.
  case invalidBody

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .trustModeMismatch: "trust_mode_mismatch"
    case .signersNotAuthorized: "signers_not_authorized"
    case .body(let error): error.rawValue
    case .invalidBody: "invalid_body"
    }
  }
}

/// The body of a `clock-reset` (docs/spec/time.md, "Reset"): the node whose mark it replaces, that mark, and why.
public struct ClockResetBody: Codable, Equatable, Sendable {
  /// The roster id of the node.
  public var nodeID: String
  /// The mark it replaces, Unix seconds: a reset applies only to a node holding exactly this mark.
  public var replacesHighWater: Int64
  /// Why, for the record: 1 to 256 printable ASCII characters, spaces included.
  public var reason: String

  public init(nodeID: String, replacesHighWater: Int64, reason: String) {
    self.nodeID = nodeID
    self.replacesHighWater = replacesHighWater
    self.reason = reason
  }

  enum CodingKeys: String, CodingKey {
    case nodeID = "node_id"
    case replacesHighWater = "replaces_high_water"
    case reason
  }

  /// The longest `reason`.
  public static let maximumReasonCount = 256

  /// Whether every member keeps its rule.
  public var isValid: Bool {
    let reasonBytes = Data(reason.utf8)
    return Token.isValid(nodeID) && (0...RosterVerifier.maximumInteger).contains(replacesHighWater)
      && (1...Self.maximumReasonCount).contains(reasonBytes.count)
      && reasonBytes.allSatisfy { (0x20...0x7E).contains($0) }
  }
}

/// A `clock-reset` whose signatures, signers and body passed against a roster. Its times are not judged here: a
/// node judges them against its own raw clock as it applies it, and a relay against its own clock.
public struct VerifiedClockReset: Sendable {
  /// The signed object exactly as verified.
  public let object: SignedObject
  public let body: ClockResetBody
  /// Logged by the caller on every acceptance.
  public let acceptedUnderDevelopmentKey: Bool
}

/// Verifies `clock-reset` objects against a node's current roster (docs/spec/time.md, "Reset"). A reset is signed as
/// a roster is, since it lowers what a node trusts of time: by a vault node's identity key with a console's presence
/// key, or under development trust by the development key alone. Audience `fleet`, at most 300 seconds long.
///
/// No time of the reset is compared with the clock here, and nothing is recorded against replay: it is the one
/// object judged against a node's raw clock, since its guarded time is the mark the reset replaces, and it works
/// once because it names that mark. A signer's standing is judged at the reset's `issued_at`, as a roster's is.
public struct ClockResetVerifier: Sendable {
  public static let maximumLifetime: Int64 = 300

  private let fleetID: UUID
  private let trust: RosterTrust
  private let clock: any VerifyingClock

  /// - Parameter clock: read by the checks every signed object gets, and compared with none of the reset's times.
  public init(fleetID: UUID, trust: RosterTrust, clock: any VerifyingClock) {
    self.fleetID = fleetID
    self.trust = trust
    self.clock = clock
  }

  private var developmentKey: CompositePublicKey? {
    if case .insecureDevelopment(let key) = trust { return key }
    return nil
  }

  public func verify(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64
  ) throws(ClockResetRejection) -> VerifiedClockReset {
    guard current.acceptedUnderDevelopmentKey == (developmentKey != nil) else { throw .trustModeMismatch }
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: fleetID, audiences: [RosterVerifier.audience],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [.clockReset: Self.maximumLifetime]),
      clock: clock, replayStore: InMemoryReplayStore())
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .clockReset,
        signers: AuthoritySigners(roster: current, developmentKey: developmentKey),
        highestEpochSeen: highestEpochSeen, presenceMayBeAnotherSigner: true, replay: .notConsulted,
        time: .stored)
    } catch {
      throw .object(error)
    }
    let header = checked.object.header
    try checkSigners(header, current: current)
    let body: ClockResetBody
    do {
      body = try StrictJSONBody.decode(ClockResetBody.self, from: checked.object.body)
    } catch {
      throw .body(error)
    }
    guard body.isValid else { throw .invalidBody }
    return VerifiedClockReset(
      object: checked.object, body: body, acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey)
  }

  /// The signatures are already verified and match the header's signer list; this checks whose they are.
  private func checkSigners(_ header: SignedObjectHeader, current: VerifiedRoster) throws(ClockResetRejection)
  {
    if developmentKey != nil {
      guard header.signer == .developmentKey, header.presenceSigner == nil else {
        throw .signersNotAuthorized
      }
      return
    }
    guard case .rosterKey(let vaultNode) = header.signer,
      case .rosterKey(let console) = header.presenceSigner,
      current.document.vaultNodes.contains(vaultNode),
      current.document.identities.first(where: { $0.id == console })?.kind == .console
    else { throw .signersNotAuthorized }
  }
}

import Foundation

/// The `gateway-sign-in` object (docs/spec/link.md, "The sign-in"): a model gateway's first message on the link it
/// dials to the coordinator, signed with its identity key. It says which identity holds the link, never authority:
/// every routed message the link then carries authenticates itself, and the coordinator acts on nothing else.
public enum GatewaySignIn {
  /// The audience every sign-in names.
  public static let audience = "coordinator"
  /// Expiry minus issued-at, at most.
  public static let maximumLifetime: Int64 = 120
  /// Bytes of the body, at most: room for its one member many times over.
  public static let maximumBodySize = 1 << 10
  /// The one service a gateway signs in for, whose permission is `node.model.serve`.
  public static let modelService = "model"
  /// Bytes of a signed sign-in at most, by the signed-object layout (docs/spec/signed-object.md, "Layout"): a header
  /// naming the longest signer ids, the largest body, and as many signatures as an object carries, its identity one
  /// and a presence one, which its checks refuse as `signers_not_authorized`. A link holds the message before its
  /// sign-in to this, so every sign-in is answered by its checks.
  public static let maximumCount: Int = {
    let long = 4
    let signatures = SignedObject.maximumSignatureCount
    // A roster key's kind, its id as a `short` token, and the signature's role.
    let label = 1 + (1 + Token.maximumCount) + 1
    // The protocol version and the suite; the object type; the fleet and unique ids; issued-at, expiry, epoch and
    // roster version; the signer list; the audience.
    let header =
      3 * 2 + (1 + ObjectType.gatewaySignIn.name.utf8.count) + 2 * 16 + 4 * 8 + (1 + signatures * label)
      + (1 + audience.utf8.count)
    let body = SignedObject.saltCount + maximumBodySize
    let signature = label + long + MLDSA65ECDSAP256SHA512.maximumSignatureCount
    return long + header + SignedObject.digestCount + long + body + 1 + signatures * signature
  }()

  /// The body: strict I-JSON with exactly this member.
  public struct Body: Codable, Equatable, Sendable {
    /// The service the link serves: ``GatewaySignIn/modelService``.
    public var service: String

    public init(service: String) { self.service = service }
  }
}

/// Why a gateway sign-in was refused. ``reason`` is a stable string suitable as a metric label.
public enum GatewaySignInRejection: Error, Equatable, Sendable {
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// It carries a presence signature: a sign-in is signed with the identity key alone.
  case signersNotAuthorized
  /// The body is over ``GatewaySignIn/maximumBodySize``.
  case bodyTooLarge
  /// The body is not strict I-JSON for a sign-in.
  case body(StrictJSONBodyError)
  /// `service` is not ``GatewaySignIn/modelService``.
  case invalidBody
  /// The signer is not a `node`.
  case wrongIdentityKind
  /// The signer is named in `vault_nodes`. A roster that grants such an identity `node.model.serve` is refused at
  /// load; this holds whatever the roster grants.
  case vaultNodeServes
  /// The signer does not hold the service's permission now; the reason is the evaluator's.
  case permissionDenied(AuthorizationDenial)

  public var reason: String {
    switch self {
    case .object(let rejection): rejection.rawValue
    case .signersNotAuthorized: "signers_not_authorized"
    case .bodyTooLarge: "body_too_large"
    case .body(let error): error.rawValue
    case .invalidBody: "invalid_body"
    case .wrongIdentityKind: "wrong_identity_kind"
    case .vaultNodeServes: "vault_node_serves"
    case .permissionDenied(let denial): denial.rawValue
    }
  }
}

/// A sign-in that passed verification and was recorded against replay: ``signer`` may hold the link until
/// ``servesUntil``. Once that second has passed the caller ends the link's sessions and closes it with
/// ``LinkCloseCode/refused``, as it does when a roster it adopts no longer lets the signer serve, which
/// ``GatewaySignInVerifier/recheck(_:against:at:)`` tells: nothing here watches the clock or the roster after the
/// commit.
public struct VerifiedGatewaySignIn: Equatable, Sendable {
  /// The gateway's roster id.
  public let signer: String
  /// The epoch in the sign-in's header: the signer's claim, at least the highest epoch the verifier was given, and
  /// not the epoch of the roster it was checked against.
  public let epoch: UInt64
  /// With the signer, names the sign-in.
  public let uniqueID: UUID
  /// Unix seconds: the last second the signer may serve. That is the latest second through which a binding live at
  /// the check grants it `node.model.serve`, or the signer's own expiry if that comes first, since a signer past it
  /// holds no permission. Nil only when neither expires: a serving binding with no expiry, and no expiry on the
  /// signer.
  public let servesUntil: Int64?
  /// Callers log it on every acceptance.
  public let acceptedUnderDevelopmentKey: Bool
}

/// A sign-in that passed every check but is not yet recorded against replay. Only the verifier that checked it can
/// commit it.
public struct CheckedGatewaySignIn: Sendable {
  fileprivate let pending: VerifiedGatewaySignIn
  /// The latest second a serving binding lasts, nil for one with no expiry. The signer's own expiry is not in it:
  /// the signed-object commit refuses a signer expired since the check as `signer_expired`.
  fileprivate let bindingsUntil: Int64?
  fileprivate let checked: CheckedObject
  fileprivate let verifier: SignedObjectVerifier
  fileprivate let checkedBy: GatewaySignInVerifierInstance

  public var object: SignedObject { checked.object }
}

private final class GatewaySignInVerifierInstance: Sendable {}

/// Verifies gateway sign-ins against the listener's current roster (docs/spec/link.md, "The sign-in"), in this order:
/// every signed-object check, replay included; the identity key alone; the body; then the signer: a node, not a vault
/// node, holding the service's permission now. A copy the replay store holds is refused as
/// ``SignedObjectRejection/replayed``: a sign-in is never answered as a repeat.
///
/// For whoever wires it into a listener: a sign-in comes from a connection nothing has authenticated yet, so the
/// listener takes one of its verification slots for unauthenticated objects before ``check(_:current:highestEpochSeen:)``,
/// as it does for a hello. And the replay store must be the listener's persistent one, never one in memory: a
/// listener that restarted with an empty store would take a captured sign-in again while it is fresh.
public struct GatewaySignInVerifier: Sendable {
  private let clock: any VerifyingClock
  private let replayStore: any ReplayStore
  private let instance = GatewaySignInVerifierInstance()

  public init(clock: any VerifyingClock, replayStore: any ReplayStore) {
    self.clock = clock
    self.replayStore = replayStore
  }

  /// Every check of `encoded` against `current`, recording nothing.
  ///
  /// - Parameter highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  public func check(
    _ encoded: Data, current: VerifiedRoster, highestEpochSeen: UInt64
  ) throws(GatewaySignInRejection) -> CheckedGatewaySignIn {
    let verifier = SignedObjectVerifier(
      policy: VerifierPolicy(
        fleetID: current.document.fleetID, audiences: [GatewaySignIn.audience],
        minimumSuite: SignatureSuite(rawValue: current.document.minimumSuite),
        maximumLifetimes: [.gatewaySignIn: GatewaySignIn.maximumLifetime]),
      clock: clock, replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try verifier.check(
        encoded, expecting: .gatewaySignIn, signers: current, highestEpochSeen: highestEpochSeen)
    } catch {
      throw .object(error)
    }
    let header = checked.object.header
    // A roster resolves roster keys alone, so a signer that verified is a roster identity.
    guard header.presenceSigner == nil, case .rosterKey(let signer) = header.signer,
      let identity = current.document.identities.first(where: { $0.id == signer })
    else { throw .signersNotAuthorized }
    guard try Self.decode(checked.object.body).service == GatewaySignIn.modelService else {
      throw .invalidBody
    }
    let serving = try Self.serving(
      identity, in: current, evidence: AuthorizationEvidence(checked), at: wholeSeconds(clock.now()))
    return CheckedGatewaySignIn(
      pending: VerifiedGatewaySignIn(
        signer: signer, epoch: header.epoch, uniqueID: header.uniqueID, servesUntil: serving.until,
        acceptedUnderDevelopmentKey: checked.acceptedUnderDevelopmentKey),
      bindingsUntil: serving.bindingsUntil, checked: checked, verifier: verifier, checkedBy: instance)
  }

  /// Checks the signer of a link held under `held` against `roster`, a roster the listener adopts, at `now`, in Unix
  /// seconds. It returns `held` with the last second its signer may now serve, which a roster may move either way,
  /// or throws the reason it may no longer serve, and then the listener ends the link's sessions and closes it with
  /// ``LinkCloseCode/refused``. It judges the signer as a sign-in does, by the same code: removed from the roster,
  /// ``SignedObjectRejection/unknownSigner``; suspended or revoked, ``SignedObjectRejection/signerNotActive``; past
  /// its expiry, ``SignedObjectRejection/signerExpired``; then ``GatewaySignInRejection/wrongIdentityKind``,
  /// ``GatewaySignInRejection/vaultNodeServes``, and the evaluator's `permission_not_granted` once no binding grants
  /// `node.model.serve`, or `binding_expired` once every one that does has expired. The roster's epoch is not
  /// compared: a new epoch alone ends nothing.
  public static func recheck(
    _ held: VerifiedGatewaySignIn, against roster: VerifiedRoster, at now: Int64
  ) throws(GatewaySignInRejection) -> VerifiedGatewaySignIn {
    guard let identity = roster.document.identities.first(where: { $0.id == held.signer }) else {
      throw .object(.unknownSigner)
    }
    guard identity.status == .active else { throw .object(.signerNotActive) }
    if let expires = identity.expires, now > expires { throw .object(.signerExpired) }
    // The held sign-in's suite is not compared with the roster's `minimum_suite`. That is harmless while
    // suite 1 is the only one; once another suite exists, a held link must also be checked against a
    // raised floor here.
    let serving = try serving(identity, in: roster, evidence: .none, at: now)
    return VerifiedGatewaySignIn(
      signer: held.signer, epoch: held.epoch, uniqueID: held.uniqueID, servesUntil: serving.until,
      acceptedUnderDevelopmentKey: held.acceptedUnderDevelopmentKey)
  }

  /// The checks of a sign-in's signer after its standing, which a sign-in and a held link's recheck share: a node,
  /// not a vault node, holding `node.model.serve` at `now`. Then until when: ``bindingsUntil(_:in:at:)``, and that
  /// capped by the identity's own expiry, since an identity past it holds no permission.
  private static func serving(
    _ identity: RosterIdentity, in roster: VerifiedRoster, evidence: AuthorizationEvidence, at now: Int64
  ) throws(GatewaySignInRejection) -> (bindingsUntil: Int64?, until: Int64?) {
    guard identity.kind == .node else { throw .wrongIdentityKind }
    guard !roster.document.vaultNodes.contains(identity.id) else { throw .vaultNodeServes }
    if case .denied(let denial) = GrantEvaluator(roster: roster).holds(
      .nodeModelServe, by: identity.id, evidence: evidence, at: now)
    {
      throw .permissionDenied(denial)
    }
    let bindingsUntil = bindingsUntil(identity, in: roster.document, at: now)
    return (bindingsUntil, [bindingsUntil, identity.expires].compactMap { $0 }.min())
  }

  /// Records a checked sign-in against replay in the verifier's replay store. Time passes between check and commit,
  /// so a sign-in whose serving bindings have all expired since is refused as `binding_expired`, recording nothing, as
  /// one that has expired, or whose signer has, is. A copy committed first refuses this one as
  /// ``SignedObjectRejection/replayed``.
  public func commit(_ checked: CheckedGatewaySignIn) throws(GatewaySignInRejection) -> VerifiedGatewaySignIn
  {
    guard checked.checkedBy === instance else { throw .object(.checkedByAnotherVerifier) }
    if let bindingsUntil = checked.bindingsUntil, wholeSeconds(clock.now()) > bindingsUntil {
      throw .permissionDenied(.bindingExpired)
    }
    do {
      _ = try checked.verifier.commit(checked.checked)
    } catch {
      throw .object(error)
    }
    return checked.pending
  }

  /// The latest second through which a binding of `identity` live at `now` grants `node.model.serve`, nil when one
  /// has no expiry. `identity` holds the permission at `now`; as the grant evaluator judges a binding, one is live
  /// through the second it expires.
  private static func bindingsUntil(
    _ identity: RosterIdentity, in document: RosterDocument, at now: Int64
  ) -> Int64? {
    var latest = now
    for binding in identity.bindings where binding.expires.map({ now <= $0 }) ?? true {
      guard
        let role = document.roles.first(where: { $0.name == binding.role }),
        role.grants.contains(where: { $0.permission == Permission.nodeModelServe.name })
      else { continue }
      guard let expires = binding.expires else { return nil }
      latest = max(latest, expires)
    }
    return latest
  }

  /// The size, then strict I-JSON.
  private static func decode(_ encoded: Data) throws(GatewaySignInRejection) -> GatewaySignIn.Body {
    guard encoded.count <= GatewaySignIn.maximumBodySize else { throw .bodyTooLarge }
    do {
      return try StrictJSONBody.decode(GatewaySignIn.Body.self, from: encoded)
    } catch {
      throw .body(error)
    }
  }
}

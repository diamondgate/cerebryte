import CerebryteProtocol
import Foundation

/// Why the device refused the authority's response. ``reason`` is a stable string suitable as a metric label; every
/// refusal is an `enrollment_response_refused`, except `engine_too_old`, which means the device's engine is behind the
/// fleet's.
public enum EnrollmentResponseRejection: Error, Equatable, Sendable {
  /// Larger than ``EnrollmentResponse/maximumCount``: not read at all.
  case tooLarge
  /// The signed object itself failed verification.
  case object(SignedObjectRejection)
  /// Not one identity signature, by the authority the bundle's key hash pinned.
  case signerMismatch
  case body(StrictJSONBodyError)
  /// The response answers another request, or another claim under this request's id.
  case requestMismatch
  /// The box did not open with this request's reply key.
  case box(SealedBoxRejection)
  /// The sealed plaintext is not a response: not strict JSON of the right shape, or no rosters.
  case invalidResponse
  /// The response assigns another id than the device asked for.
  case idMismatch
  /// The trust does not fit the authority: development trust from a vault node, production trust from the
  /// development key, or a development key other than the authority's.
  case trustMismatch
  /// The chain does not verify from the trust.
  case roster(RosterRejection)
  /// The newest roster does not name the responding key as an active vault node.
  case authorityNotVaultNode
  /// The newest roster does not list the device, active, under exactly its kind, keys and protection.
  case deviceNotListed
  /// The roster that added the device was not presence-signed by the console the device's fingerprint showed.
  case consoleMismatch
  /// The response's checkpoint is not the authority's, or does not name the response's roster by its version, content
  /// hash and epoch.
  case checkpointMismatch
  /// The chain the device caught up does not reach the roster the checkpoint names: it stops before it, skips it,
  /// or holds another roster at its version.
  case chainMismatch
  /// The checkpoint does not verify against the roster it names.
  case checkpoint(RosterCheckpointRejection)

  public var reason: String {
    switch self {
    case .tooLarge: "response_too_large"
    case .object(let rejection): rejection.rawValue
    case .signerMismatch: "response_signer_mismatch"
    case .body(let error): error.rawValue
    case .requestMismatch: "request_mismatch"
    case .box(let rejection): rejection.rawValue
    case .invalidResponse: "invalid_response"
    case .idMismatch: "id_mismatch"
    case .trustMismatch: "trust_mismatch"
    case .roster(let rejection): rejection.reason
    case .authorityNotVaultNode: "authority_not_vault_node"
    case .deviceNotListed: "device_not_listed"
    case .consoleMismatch: "console_mismatch"
    case .checkpointMismatch: "checkpoint_mismatch"
    case .chainMismatch: "chain_mismatch"
    case .checkpoint(let rejection): rejection.reason
    }
  }
}

/// What the device adopts from a response that passed every check, after catching up: the fleet trust, its id, and
/// the verified roster chain from version 1 to the roster that adds it. Nothing is written here; the caller writes the
/// trust file, pins the id and stores the chain, and only with this value in hand.
public struct EnrollmentAdoption: Sendable {
  public let trust: FleetTrust
  public let id: String
  public let rosters: [VerifiedRoster]
}

/// A response that passed every check the device can make before it holds the chain: signed by the pinned authority,
/// answering this request, opened with the reply key, assigning the id asked for, with a trust that fits the
/// authority and a checkpoint of the authority's naming the roster that adds the device. The device then catches up
/// from version 1 to that roster (``rosterVersion``) and calls ``adopt(chain:clock:)``.
public struct OpenedEnrollmentResponse: Sendable {
  public let trust: FleetTrust
  public let id: String
  /// The version of the roster that adds the device, which the chain must reach.
  public let rosterVersion: UInt64
  let rosterHash: Data
  let checkpoint: Data
  let authority: VerifiedAuthority
  let claim: EnrollmentClaim
}

extension PendingEnrollment {
  /// Checks the authority's response to this request (docs/spec/enrollment.md, "Adoption"), up to the catch-up.
  public func open(
    _ response: Data, replyKey: PrekeyPrivateKey, clock: any VerifyingClock
  ) throws(EnrollmentResponseRejection) -> OpenedEnrollmentResponse {
    try OpenedEnrollmentResponse.open(
      response, authority: authority, claim: claim, replyKey: replyKey, clock: clock)
  }
}

extension OpenedEnrollmentResponse {
  /// The checks in order: the size; the signature by the pinned authority; the request id and claim hash; the box
  /// under the reply key; the id; the trust against the authority; the roster's minimum engine version against
  /// `engineVersion`; then the checkpoint names the response's roster.
  static func open(
    _ response: Data, authority: VerifiedAuthority, claim: EnrollmentClaim, replyKey: PrekeyPrivateKey,
    clock: any VerifyingClock, maximumCount: Int = EnrollmentResponse.maximumCount,
    engineVersion: SemanticVersion = .engine
  ) throws(EnrollmentResponseRejection) -> OpenedEnrollmentResponse {
    guard response.count <= maximumCount else { throw .tooLarge }
    let object = try verifiedObject(response, authority: authority, clock: clock)
    let body: EnrollmentResponseBody
    do {
      body = try StrictJSONBody.decode(EnrollmentResponseBody.self, from: object.body)
    } catch {
      throw .body(error)
    }
    guard body.requestID == claim.requestID, body.requestHash == claim.hash else { throw .requestMismatch }
    let plaintext = try openBox(body.sealed, of: object.header, claim: claim, replyKey: replyKey)
    guard plaintext.id == claim.id else { throw .idMismatch }
    let trust = try fleetTrust(plaintext.trust, authority: authority)
    guard let roster = try? SignedObject(parsing: plaintext.roster), roster.header.objectType == .roster
    else { throw .invalidResponse }
    // Before the rest of the roster, as a node reads it: a roster for a newer engine may have what this one cannot
    // decode, and the version is what to report then. The response's signature vouches for the roster.
    do {
      try RosterVerifier.checkMinimumEngineVersion(of: roster.body, engine: engineVersion)
    } catch {
      throw .roster(error)
    }
    guard let document = try? StrictJSONBody.decode(RosterDocument.self, from: roster.body) else {
      throw .invalidResponse
    }
    guard let checkpoint = try? SignedObject(parsing: plaintext.checkpoint),
      checkpoint.header.objectType == .rosterCheckpoint, checkpoint.header.signer == authority.signer,
      checkpoint.header.presenceSigner == nil,
      let named = try? StrictJSONBody.decode(CheckpointBody.self, from: checkpoint.body),
      named.rosterHash == roster.contentHash, checkpoint.header.rosterVersion == document.version,
      checkpoint.header.epoch == document.epoch
    else { throw .checkpointMismatch }
    return OpenedEnrollmentResponse(
      trust: trust, id: plaintext.id, rosterVersion: document.version, rosterHash: roster.contentHash,
      checkpoint: plaintext.checkpoint, authority: authority, claim: claim)
  }

  /// Verifies `chain`, the rosters the device caught up from version 1 in order, from the trust, as a node verifies
  /// its chain, up to the roster the checkpoint names; rosters after it are left for the node's own catch-up. Then
  /// the roster that adds the device must name the authority (production) and the device, carry the fingerprinted
  /// console's presence signature (production), and the checkpoint must verify against it.
  public func adopt(
    chain: [Data], clock: any VerifyingClock, engineVersion: SemanticVersion = .engine
  ) throws(EnrollmentResponseRejection) -> EnrollmentAdoption {
    let rosters = try Self.verifiedChain(
      chain, through: rosterVersion, trust: trust, clock: clock, engineVersion: engineVersion)
    guard let head = rosters.last, head.rosterVersion == rosterVersion, head.contentHash == rosterHash else {
      throw .chainMismatch
    }
    let document = head.document
    let now = wholeSeconds(clock.now())
    if case .rosterKey(let vaultNode) = authority.signer {
      guard document.vaultNodes.contains(vaultNode),
        document.identities.contains(where: {
          $0.id == vaultNode && $0.isActive(at: now)
            && $0.identityKey.publicKey == authority.identityKey.rawRepresentation
        })
      else { throw .authorityNotVaultNode }
    }
    guard
      document.identities.contains(where: {
        $0.id == claim.id && $0.kind == claim.kind && $0.identityKey == claim.identityKey
          && $0.presenceKey == claim.presenceKey && $0.isActive(at: now)
      })
    else { throw .deviceNotListed }
    if let console = authority.console, let presenceKey = authority.consolePresenceKey {
      try Self.checkConsole(console, presenceKey, added: claim.id, in: rosters, trust: trust)
    }
    do {
      _ = try trust.checkpointVerifier(clock: clock, replayStore: InMemoryReplayStore()).reverify(
        checkpoint, current: head)
    } catch {
      throw .checkpoint(error)
    }
    return EnrollmentAdoption(trust: trust, id: id, rosters: rosters)
  }

  private static func verifiedObject(
    _ response: Data, authority: VerifiedAuthority, clock: any VerifyingClock
  ) throws(EnrollmentResponseRejection) -> SignedObject {
    let header: SignedObjectHeader
    do {
      header = try SignedObject(parsing: response).header
    } catch {
      throw .object(error)
    }
    guard header.signer == authority.signer, header.presenceSigner == nil else { throw .signerMismatch }
    do {
      return try PinnedSigner(reference: authority.signer, key: authority.identityKey).check(
        response, expecting: .enrollmentResponse, fleetID: authority.fleetID,
        maximumLifetime: EnrollmentResponse.maximumLifetime, clock: clock)
    } catch {
      throw error == .invalidSignature ? .signerMismatch : .object(error)
    }
  }

  private static func openBox(
    _ sealed: Data, of header: SignedObjectHeader, claim: EnrollmentClaim, replyKey: PrekeyPrivateKey
  ) throws(EnrollmentResponseRejection) -> EnrollmentResponsePlaintext {
    let plaintext: Data
    do {
      plaintext = try SealedBox.enrollmentBox(parsing: sealed).open(
        as: claim.id,
        binding: EnrollmentResponse.binding(
          fleetID: header.fleetID, signer: header.signer, uniqueID: header.uniqueID),
        minimumSuite: .compositeMLDSA65ECDSAP256,
        privateKey: { $0 == claim.requestID ? replyKey : nil })
    } catch {
      throw .box(error)
    }
    guard let decoded = try? StrictJSONBody.decode(EnrollmentResponsePlaintext.self, from: plaintext) else {
      throw .invalidResponse
    }
    return decoded
  }

  private static func fleetTrust(
    _ trust: ResponseTrust, authority: VerifiedAuthority
  ) throws(EnrollmentResponseRejection) -> FleetTrust {
    switch (trust.mode, trust.genesisAnchor, trust.developmentKey, authority.signer) {
    case ("development", nil, let key?, .developmentKey) where key == authority.identityKey.rawRepresentation:
      return FleetTrust(
        fleetID: authority.fleetID, rosters: .insecureDevelopment(developmentKey: authority.identityKey))
    case ("production", let anchor?, nil, .rosterKey):
      guard let vaultNodeKey = try? CompositePublicKey(rawRepresentation: anchor.vaultNodeKey),
        let consolePresenceKey = try? CompositePublicKey(rawRepresentation: anchor.consolePresenceKey)
      else { throw .trustMismatch }
      return FleetTrust(
        fleetID: authority.fleetID,
        rosters: .production(
          genesisAnchor: GenesisAnchor(
            vaultNode: anchor.vaultNode, vaultNodeKey: vaultNodeKey, console: anchor.console,
            consolePresenceKey: consolePresenceKey)))
    default:
      throw .trustMismatch
    }
  }

  /// Every roster in turn from the trust, as a node verifies its chain, recording only in a store of its own, until
  /// one reaches `version`.
  private static func verifiedChain(
    _ encoded: [Data], through version: UInt64, trust: FleetTrust, clock: any VerifyingClock,
    engineVersion: SemanticVersion
  ) throws(EnrollmentResponseRejection) -> [VerifiedRoster] {
    let verifier = trust.rosterVerifier(
      clock: clock, replayStore: InMemoryReplayStore(), engineVersion: engineVersion)
    var rosters: [VerifiedRoster] = []
    for roster in encoded where (rosters.last?.rosterVersion ?? 0) < version {
      do {
        rosters.append(
          try verifier.verify(
            roster, current: rosters.last, highestEpochSeen: rosters.last?.document.epoch ?? 0))
      } catch {
        throw .roster(error)
      }
    }
    return rosters
  }

  /// The roster that first lists `id` was presence-signed by `console`, holding `presenceKey` in the roster before
  /// it (or in the genesis anchor).
  private static func checkConsole(
    _ console: String, _ presenceKey: CompositePublicKey, added id: String, in rosters: [VerifiedRoster],
    trust: FleetTrust
  ) throws(EnrollmentResponseRejection) {
    guard let index = rosters.firstIndex(where: { $0.document.identities.contains { $0.id == id } }),
      let header = try? SignedObject(parsing: rosters[index].encoded).header,
      header.presenceSigner == .rosterKey(console)
    else { throw .consoleMismatch }
    let held: Data?
    if index > 0 {
      held = rosters[index - 1].document.identities.first { $0.id == console }?.presenceKey?.publicKey
    } else if case .production(let anchor?) = trust.rosters, anchor.console == console {
      held = anchor.consolePresenceKey.rawRepresentation
    } else {
      held = nil
    }
    guard held == presenceKey.rawRepresentation else { throw .consoleMismatch }
  }
}

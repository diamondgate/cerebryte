import CerebryteProtocol
import Foundation

/// Why the device refused the authority's response. ``reason`` is a stable string suitable as a metric label; every
/// refusal is an `enrollment_response_refused`.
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
    }
  }
}

/// What the device adopts from a response that passed every check: the fleet trust, its id, and the verified roster
/// chain. Nothing is written here; the caller writes the trust file, pins the id and stores the chain, and only with
/// this value in hand.
public struct EnrollmentAdoption: Sendable {
  public let trust: FleetTrust
  public let id: String
  public let rosters: [VerifiedRoster]
}

extension PendingEnrollment {
  /// Checks the authority's response to this request (docs/spec/enrollment.md, "Adoption").
  public func adopt(
    _ response: Data, replyKey: PrekeyPrivateKey, clock: any WallClock
  ) throws(EnrollmentResponseRejection) -> EnrollmentAdoption {
    try EnrollmentAdoption.check(
      response, authority: authority, claim: claim, replyKey: replyKey, clock: clock)
  }
}

extension EnrollmentAdoption {
  /// The checks in order: the size; the signature by the pinned authority; the request id and claim hash; the box under the
  /// reply key; the id; the trust against the authority; the chain from that trust; then the newest roster names
  /// the authority (production) and the device, and the roster that added the device carries the fingerprinted
  /// console's presence signature (production).
  static func check(
    _ response: Data, authority: VerifiedAuthority, claim: EnrollmentClaim, replyKey: PrekeyPrivateKey,
    clock: any WallClock, maximumCount: Int = EnrollmentResponse.maximumCount
  ) throws(EnrollmentResponseRejection) -> EnrollmentAdoption {
    guard response.count <= maximumCount else { throw .tooLarge }
    let object = try verifiedObject(response, authority: authority, clock: clock)
    let body: EnrollmentResponseBody
    do {
      body = try StrictJSONBody.decode(EnrollmentResponseBody.self, from: object.body)
    } catch {
      throw .body(error)
    }
    guard body.requestID == claim.requestID, body.requestHash == claim.hash else { throw .requestMismatch }
    let plaintext = try open(body.sealed, of: object.header, claim: claim, replyKey: replyKey)
    guard plaintext.id == claim.id else { throw .idMismatch }
    let trust = try fleetTrust(plaintext.trust, authority: authority)
    let rosters = try verifiedChain(plaintext.rosters, trust: trust, clock: clock)
    guard let head = rosters.last?.document else { throw .invalidResponse }
    let now = wholeSeconds(clock.now())
    if case .rosterKey(let vaultNode) = authority.signer {
      guard head.vaultNodes.contains(vaultNode),
        head.identities.contains(where: {
          $0.id == vaultNode && $0.isActive(at: now)
            && $0.identityKey.publicKey == authority.identityKey.rawRepresentation
        })
      else { throw .authorityNotVaultNode }
    }
    guard
      head.identities.contains(where: {
        $0.id == claim.id && $0.kind == claim.kind && $0.identityKey == claim.identityKey
          && $0.presenceKey == claim.presenceKey && $0.isActive(at: now)
      })
    else { throw .deviceNotListed }
    if let console = authority.console, let presenceKey = authority.consolePresenceKey {
      try checkConsole(console, presenceKey, added: claim.id, in: rosters, trust: trust)
    }
    return EnrollmentAdoption(trust: trust, id: plaintext.id, rosters: rosters)
  }

  private static func verifiedObject(
    _ response: Data, authority: VerifiedAuthority, clock: any WallClock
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

  private static func open(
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

  /// Every roster in turn from the trust, as a node verifies its chain, recording only in a store of its own.
  private static func verifiedChain(
    _ encoded: [Data], trust: FleetTrust, clock: any WallClock
  ) throws(EnrollmentResponseRejection) -> [VerifiedRoster] {
    let verifier = trust.rosterVerifier(clock: clock, replayStore: InMemoryReplayStore())
    var rosters: [VerifiedRoster] = []
    for roster in encoded {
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

extension RosterIdentity {
  /// Active status and not past its expiry, if any, at `now` (Unix seconds).
  fileprivate func isActive(at now: Int64) -> Bool {
    status == .active && (expires.map { now <= $0 } ?? true)
  }
}

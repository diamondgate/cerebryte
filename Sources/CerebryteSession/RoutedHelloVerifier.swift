import CerebryteProtocol
import Foundation

/// The coordinator's check of a routed `session-hello`, one addressed to a responder other than itself, before it
/// forwards the hello unchanged (docs/spec/session.md, "Routed sessions"). It checks under the coordinator's own roster
/// what the responder will check again, so the coordinator forwards nothing unauthenticated or malformed. It holds no
/// key of the session: it makes no key, signs no accept, and opens nothing.
public struct RoutedHelloVerifier: Sendable {
  /// The coordinator's own roster id. It answers its own sessions only as ``SessionHandshake/audience``, so a hello
  /// addressed to this id is no routed responder's.
  public let coordinatorID: String
  private let verifier: HandshakeVerifier
  private let replayStore: any ReplayStore

  /// - Parameters:
  ///   - highestEpochSeen: raise it only from vault-signed rosters, never from other objects.
  ///   - replayStore: where the coordinator records the hellos it takes, its own sessions' and routed ones' alike.
  public init(
    coordinatorID: String, roster: VerifiedRoster, highestEpochSeen: UInt64, clock: any VerifyingClock,
    replayStore: any ReplayStore
  ) {
    self.coordinatorID = coordinatorID
    verifier = HandshakeVerifier(roster: roster, highestEpochSeen: highestEpochSeen, clock: clock)
    self.replayStore = replayStore
  }

  /// Checks `hello` in this order, stopping at the first failure, and records nothing:
  ///
  /// 1. every signed-object check under the coordinator's roster, with the audience the hello's header names, replay
  ///    included. An audience of `coordinator` or of ``coordinatorID`` names no routed responder, and is refused
  ///    `wrong_audience` where the audience is checked;
  /// 2. it is signed by a roster identity's identity key alone, with no presence signature (`signers_not_authorized`);
  /// 3. the body is strict I-JSON with exactly its two members (the body reasons);
  /// 4. `responder` is the hello's audience (`responder_mismatch`);
  /// 5. `public_key` is an X-Wing public key HPKE will encapsulate to (`invalid_public_key`).
  public func check(_ hello: Data) throws(SessionRejection) -> CheckedRoutedHello {
    // The audience is read from the header before anything verified, only to choose the one the checks hold the hello
    // to: they refuse it at their own place in the order if the header does not parse or the signatures fail.
    let named = (try? SignedObject(parsing: hello))?.header.audience
    let audiences: Set<String> =
      if let named, named != SessionHandshake.audience, named != coordinatorID { [named] } else { [] }
    let objects = verifier.verifier(audiences: audiences, replayStore: replayStore)
    let checked: CheckedObject
    do {
      checked = try objects.check(
        hello, expecting: .sessionHello, signers: verifier.roster,
        highestEpochSeen: verifier.highestEpochSeen)
    } catch {
      throw .object(error)
    }
    let object = checked.object
    guard object.header.presenceSigner == nil, case .rosterKey(let initiator) = object.header.signer else {
      throw .signersNotAuthorized
    }
    let body = try decodeBody(SessionHelloBody.self, of: object)
    guard body.responder == object.header.audience else { throw .responderMismatch }
    _ = try sealableKey(body.publicKey)
    return CheckedRoutedHello(
      hello: RoutedHello(
        hello: hello, sessionID: Transcript.sessionID(of: object), initiator: initiator,
        responder: body.responder),
      checked: checked, verifier: objects)
  }

  /// Records `checked` against replay under (signer, unique id), so each hello opens one session at most: a copy
  /// recorded since it was checked is `replayed`.
  public func commit(_ checked: CheckedRoutedHello) throws(SessionRejection) -> RoutedHello {
    do {
      _ = try checked.verifier.commit(checked.checked)
    } catch {
      throw .object(error)
    }
    return checked.hello
  }
}

/// A routed hello that passed every check of ``RoutedHelloVerifier/check(_:)`` and is not yet recorded against replay.
public struct CheckedRoutedHello: Sendable {
  /// What the hello is, once recorded.
  public let hello: RoutedHello
  fileprivate let checked: CheckedObject
  /// The verifier that checked it, the only one that can record it.
  fileprivate let verifier: SignedObjectVerifier
}

/// A routed hello the coordinator checked and recorded, to forward as it was received.
public struct RoutedHello: Equatable, Sendable {
  /// The hello's bytes, as received.
  public let hello: Data
  /// The first 16 bytes of the hello's content hash.
  public let sessionID: SessionID
  /// The hello's signer.
  public let initiator: String
  /// The roster id the hello names as its responder and is addressed to.
  public let responder: String
}

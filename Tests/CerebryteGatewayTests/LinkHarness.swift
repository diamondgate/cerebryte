import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

/// The coordinator's side of an in-memory link: every message the gateway writes, in the order written, and each
/// write's completion, given at once unless the test holds them back, as a connection that does not drain would.
final class LinkHarness: RoutedLinkWriter {
  private struct State {
    var written: [LinkMessage] = []
    var holding = false
    var held: [@Sendable (Bool) -> Void] = []
  }

  private let state = Mutex(State())

  func write(_ message: LinkMessage, written: @escaping @Sendable (Bool) -> Void) {
    let now = state.withLock { state -> Bool in
      state.written.append(message)
      if state.holding { state.held.append(written) }
      return !state.holding
    }
    if now { written(true) }
  }

  /// Every message written, in order.
  var messages: [LinkMessage] { state.withLock { $0.written } }

  /// The `ended` messages written, in order.
  var ends: [LinkMessage] { messages.filter { $0.kind == .ended } }

  /// Holds back the completion of every write from now on.
  func hold() { state.withLock { $0.holding = true } }

  /// Completes the oldest write held back, as `written`.
  func releaseOne(written: Bool = true) {
    let next = state.withLock { state in state.held.isEmpty ? nil : state.held.removeFirst() }
    next?(written)
  }

  /// Completes every write held back, each as `written`, and holds none from now on.
  func release(written: Bool = true) {
    let held = state.withLock { state in
      defer {
        state.held = []
        state.holding = false
      }
      return state.held
    }
    for completion in held { completion(written) }
  }

  /// The reply written to exchange `requestID`, an accept or an answer, waited for.
  func reply(to requestID: UInt64) async throws -> LinkReply {
    var found: LinkReply?
    try await eventually {
      found =
        messages.lazy.compactMap { message -> LinkReply? in
          switch message {
          case .accept(requestID, let reply), .answer(requestID, let reply): reply
          default: nil
          }
        }.first
      return found != nil
    }
    return try #require(found)
  }

  /// Where in the messages written the reply to `requestID` is.
  func index(ofReplyTo requestID: UInt64) -> Int? {
    messages.firstIndex { [.accept, .answer].contains($0.kind) && $0.requestID == requestID }
  }
}

/// A composed gateway answering over the exchanges of one link, the harness its coordinator, and the request ids the
/// coordinator gives its exchanges.
final class LinkScene {
  let scene: GatewayScene
  let gateway: ComposedGateway
  let exchanges: RoutedExchanges
  let harness = LinkHarness()
  /// What the wait for an answer carrying a change of the standing sleeps by.
  let sleepClock = ManualSleepClock()
  let link: RoutedExchanges.Link
  /// The roster the initiators hold.
  let roster: VerifiedRoster
  private let lastRequestID = Mutex<UInt64>(0)

  init(
    _ scene: GatewayScene, chain: [VerifiedRoster]? = nil, settings: GatewaySettings = GatewaySettings(),
    interleaving: RoutedExchanges.Interleaving = RoutedExchanges.Interleaving(),
    sessionInterleaving: GatewaySessions.Interleaving = GatewaySessions.Interleaving(),
    transport: FakeTransport = FakeTransport([])
  ) throws {
    self.scene = scene
    roster = chain?.last ?? scene.roster
    gateway = try scene.gateway(
      on: try scene.enrolled(chain: chain), settings: settings, transport: transport,
      interleaving: sessionInterleaving)
    exchanges = RoutedExchanges(
      sessions: gateway.sessions, settings: settings, metrics: gateway.metrics, timer: LinkTimer(sleepClock),
      closeWait: .nanoseconds(DialedLinkTimings().closeWait.nanoseconds), interleaving: interleaving)
    link = exchanges.open(harness)
  }

  var store: SessionStore { gateway.sessions.store }

  /// The next request id the coordinator gives an exchange.
  func nextRequestID() -> UInt64 {
    lastRequestID.withLock { id in
      id += 1
      return id
    }
  }

  /// A handshake by `id` toward the gateway for the model service.
  func initiator(as id: String = Fleet.phone) throws -> SessionInitiator {
    try SessionInitiator(
      identity: SessionIdentity(id: id, key: scene.fleet.key(id)), responder: GatewayScene.gateway,
      service: .model, roster: roster, highestEpochSeen: roster.document.epoch, clock: scene.clock)
  }

  /// Forwards `initiator`'s hello as a new exchange, and answers its request id and the accept's reply.
  func hello(
    _ initiator: SessionInitiator, origin: LinkOrigin = .direct
  ) async throws -> (requestID: UInt64, reply: LinkReply) {
    let id = nextRequestID()
    #expect(link.hello(requestID: id, origin: origin, sessionHello: initiator.hello) == .taken)
    return (id, try await harness.reply(to: id))
  }

  /// Forwards `frame` as a new exchange and answers its reply.
  func frame(_ frame: Data) async throws -> LinkReply {
    let id = nextRequestID()
    #expect(link.frame(requestID: id, frame) == .taken)
    return try await harness.reply(to: id)
  }

  /// A whole handshake by `id` from `origin`: the client's open session, and its hello's request id.
  func opened(
    as id: String = Fleet.phone, origin: LinkOrigin = .direct
  ) async throws -> (session: InitiatorSession, helloRequestID: UInt64) {
    let initiator = try initiator(as: id)
    let (helloID, accept) = try await hello(initiator, origin: origin)
    #expect(accept.status == 200)
    let (session, finish) = try initiator.accept(accept.body)
    #expect(try await frame(finish) == LinkReply(status: 204, body: Data()))
    return (session, helloID)
  }

  /// A request the gateway answers with a response of its own: a path its API has no operation for.
  static let request = SessionRequest(method: "GET", path: "/nothing-here")
}

import CerebryteAPI
import CerebryteDeviceEnrollment
import CerebryteJobs
import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionClient
import CerebryteSessionServer
import CerebryteTestSupport
import Foundation
import Logging
import OpenAPIRuntime
import Synchronization

/// A coordinator in memory, as far as the gateway reaches it: the signed directory outside a session, and its session,
/// answered by a session table of the coordinator's own service as ``GatewayScene/coordinator``, in which it answers
/// `readDirectory` alone. It serves the rosters and checkpoint the test publishes, and counts the directory reads it
/// answers outside a session and inside one.
final class FakeCoordinator: SessionCarrier, EnrollmentTransport {
  struct State {
    var chain: [VerifiedRoster]
    var checkpoint: Data?
    var readsOutside = 0
    var readsInside = 0
    /// Whether it answers nothing, as a coordinator that cannot be reached.
    var unreachable = false
  }

  /// What the coordinator holds, shared with its session table.
  final class Published: Sendable {
    let state: Mutex<State>

    init(_ state: State) { self.state = Mutex(state) }
  }

  private let published: Published
  private let store: SessionStore
  private let identity: SessionIdentity

  /// The directory reads answered outside a session, and inside one.
  var reads: (outside: Int, inside: Int) { published.state.withLock { ($0.readsOutside, $0.readsInside) } }

  init(_ scene: GatewayScene, chain: [VerifiedRoster], checkpoint: Data?) {
    let published = Published(State(chain: chain, checkpoint: checkpoint))
    self.published = published
    identity = SessionIdentity(id: GatewayScene.coordinator, key: scene.coordinatorKey)
    let metrics = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
    let logger = Logger(label: "test") { _ in CapturedLog() }
    store = SessionStore(
      settings: SessionSettings(), clock: scene.clock, signingClock: scene.clock,
      roster: {
        published.state.withLock { state in
          state.chain.last.map { RosterHolder.Trust(roster: $0, highestEpochSeen: $0.document.epoch) }
        }
      },
      replayStore: InMemoryReplayStore(), metrics: metrics,
      alerts: AlertSink(metrics: metrics, clock: scene.clock, logger: logger), logger: logger,
      frameFreshness: JobObjects.heartbeatFreshness)
  }

  func publish(_ roster: VerifiedRoster, checkpoint: Data?) {
    published.state.withLock {
      $0.chain.append(roster)
      $0.checkpoint = checkpoint
    }
  }

  /// Answers nothing from now on, as a coordinator that cannot be reached.
  func becomeUnreachable() { published.state.withLock { $0.unreachable = true } }

  private func reachable() throws {
    if published.state.withLock({ $0.unreachable }) { throw NotCarried() }
  }

  private func delivered(after request: Data) -> DeliveredRosters {
    let after = (try? SignedObject(parsing: request).header.rosterVersion) ?? 0
    return published.state.withLock { state in
      DeliveredRosters(
        rosters: state.chain.filter { $0.rosterVersion > after }.map(\.encoded),
        rosterVersion: state.chain.last?.rosterVersion ?? 0, checkpoint: state.checkpoint)
    }
  }

  func directory(_ request: Data) async throws -> CarrierAnswer<DeliveredRosters> {
    try reachable()
    published.state.withLock { $0.readsOutside += 1 }
    return .answer(delivered(after: request))
  }

  func responder() async throws -> CarrierAnswer<ResponderHint> { .answer(ResponderHint(id: identity.id)) }

  func open(_ hello: Data) async throws -> CarrierAnswer<Data> {
    try reachable()
    do {
      return .answer(try store.open(hello, as: identity, from: .direct))
    } catch {
      return .refused(CoordinatorProblem(status: 403, reason: "\(error)"))
    }
  }

  func exchange(_ frame: Data) async throws -> CarrierAnswer<Data?> {
    let outcome: FrameOutcome
    do {
      outcome = try store.receive(frame, from: .direct)
    } catch {
      return .refused(CoordinatorProblem(status: 401, reason: "session_unknown"))
    }
    switch outcome {
    case .opened, .closed: return .answer(nil)
    case .ending(let close): return .answer(close)
    case .request(let request, let exchange):
      var response = SessionResponse(status: 404)
      if request.method == "POST", request.path == "/directory" {
        published.state.withLock { $0.readsInside += 1 }
        let delivered = delivered(after: request.body)
        let body = Components.Schemas.Directory(
          rosters: delivered.rosters.map { Base64EncodedData($0) },
          roster_version: Int64(delivered.rosterVersion),
          roster_checkpoint: delivered.checkpoint.map { Base64EncodedData($0) }, prekeys: [])
        response = SessionResponse(
          status: 200, contentType: "application/json", body: try JSONEncoder().encode(body))
      }
      return .answer(try store.respond(response, to: exchange, fallback: SessionResponse(status: 500)))
    }
  }

  func send(_ call: EnrollmentCall) async -> EnrollmentAnswer { .unreachable }
}

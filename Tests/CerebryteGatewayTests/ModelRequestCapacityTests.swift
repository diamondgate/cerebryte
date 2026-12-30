import CerebryteDeviceEnrollment
import CerebryteGatewayAPI
import CerebryteMetrics
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// What a model request holds while it runs and once it ended (docs/spec/gateway.md, "Capacity" and "Lifetimes"): a
// place against capacity until a read gives its end, a cancel or its retention; a reply read to its end kept for a
// read again under `model_retained_bytes`; reads answered in turn; an end its row could not record given and recorded
// again; and what may happen between a start's checks and its send. Over a fake transport: nothing reaches a network.

/// A reply of `count` bytes, more than one read gives.
private func large(_ count: Int = 300 << 10) -> FakeTransport.Script {
  .reply(status: 200, headers: [:], chunks: [Data(repeating: 7, count: count)])
}

/// A point in a start where a test runs something of its own, set once the gateway it runs in exists, and run once.
private final class Point: Sendable {
  private let action = Mutex<(@Sendable () -> Void)?>(nil)

  func set(_ run: @escaping @Sendable () -> Void) { action.withLock { $0 = run } }

  func run() {
    let run = action.withLock { action -> (@Sendable () -> Void)? in
      defer { action = nil }
      return action
    }
    run?()
  }

  /// Run after the start took its place.
  var interleaving: ModelRequests.Interleaving { ModelRequests.Interleaving(afterClaim: { self.run() }) }
  /// Run after the send read the roster, before it held the request.
  var beforeHold: ModelRequests.Interleaving { ModelRequests.Interleaving(beforeHold: { self.run() }) }
}

/// A read of `peer`'s request `id` from `offset`, answered at once.
private func read(
  _ id: UUID, from offset: Int64 = 0, by peer: String = Fleet.laptop, on gateway: ComposedGateway
) async throws -> ModelReplyRead {
  try await gateway.requests.read(ModelRequests.text(of: id), from: offset, waiting: 0, by: peer).get()
}

/// The end alone, with no bytes and no head.
private func endAlone(_ end: ModelRequestEnd, length: Int?, from offset: Int = 0) -> ModelReplyRead {
  ModelReplyRead(offset: offset, bytes: Data(), upstream: nil, end: end, length: length)
}

// MARK: Places

/// A request holds its place while it runs and, once ended, until a read gives its end: a turn and a title, both
/// finished, hold two places until both are read to their end, and then new starts are taken at once in their places,
/// with no cancel and before any retention passes.
@Test(.timeLimit(.minutes(1))) func aTurnAndATitleReadToTheirEndLeaveRoomForAnother() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply, completedReply, completedReply]))
  let turn = try gateway.start(try scene.start()).get()
  let title = try gateway.start(try scene.start()).get()
  #expect(try await gateway.ended(turn) == "completed")
  #expect(try await gateway.ended(title) == "completed")
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))
  #expect(try await gateway.readToEnd(turn).end == .completed)
  #expect(try await gateway.readToEnd(title).end == .completed)
  for _ in 0..<2 { #expect(throws: Never.self) { try gateway.start(try scene.start()).get() } }
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))
}

/// Only the read that gives the last bytes and the end frees the place: one at an earlier offset gives bytes, and the
/// place stays held.
@Test(.timeLimit(.minutes(1))) func aReadShortOfTheEndHoldsThePlace() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([large(), completedReply]))
  let id = try gateway.start(try scene.start()).get()
  #expect(try await gateway.ended(id) == "completed")
  let first = try await read(id, on: gateway)
  #expect(first.bytes.count == ModelRequests.readMaximum)
  #expect(first.end == nil)
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))
  let last = try await read(id, from: Int64(ModelRequests.readMaximum), on: gateway)
  #expect(last.bytes.count == (300 << 10) - ModelRequests.readMaximum)
  #expect(last.end == .completed)
  #expect(last.length == 300 << 10)
  #expect(throws: Never.self) { try gateway.start(try scene.start()).get() }
}

/// An ended reply no one reads holds its place, and its bytes, for the retention after its end, never let go sooner
/// for not being read: past the abandon time it is not abandoned, and it is let go with the retention, as one read to
/// its end is.
@Test(.timeLimit(.minutes(1))) func anEndedReplyNoOneReadsIsKeptForTheRetention() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([completedReply, completedReply]))
  let id = try gateway.start(try scene.start()).get()
  #expect(try await gateway.ended(id) == "completed")
  scene.clock.advance(by: TimeInterval(settings.modelReplyAbandonSeconds) + 1)
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "completed")
  scene.clock.advance(
    by: TimeInterval(settings.modelReplyRetentionSeconds - settings.modelReplyAbandonSeconds) - 2)
  gateway.requests.sweep()
  #expect(gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)) == .failure(.overCapacity))
  scene.clock.advance(by: 1)
  gateway.requests.sweep()
  #expect(try await read(id, on: gateway) == endAlone(.completed, length: 24))
  #expect(throws: Never.self) { try gateway.start(try scene.start(issuedAt: scene.clock.unixSeconds)).get() }
}

/// A cancel that races the read giving the end frees the place once, whichever comes first: one start is taken in its
/// place, and no more, while another request of the identity keeps its own.
@Test(.timeLimit(.minutes(1))) func aCancelRacingTheFinalReadFreesThePlaceOnce() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  settings.modelStreamsPerIdentity = 1
  let gate = Gate()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport([], gate: gate))
  defer { gateway.requests.endAll(because: .stopped) }
  let id = try gateway.start(try scene.start()).get()
  async let waiting = gateway.requests.read(ModelRequests.text(of: id), from: 0, waiting: 5, by: Fleet.laptop)
  try await Task.sleep(for: .milliseconds(50))
  _ = try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
  #expect(try await waiting.get().end == .canceled)
  #expect(throws: Never.self) { try gateway.start(try scene.start()).get() }
  #expect(gateway.start(try scene.start()) == .failure(.overCapacity))

  // The read first, then the cancel, beside a reply no one read, which holds its place.
  settings.modelStreamsPerIdentity = 2
  let next = try GatewayScene()
  let other = try next.gateway(
    on: try next.enrolled(), settings: settings,
    transport: FakeTransport((0..<4).map { _ in completedReply }))
  defer { other.requests.endAll(because: .stopped) }
  _ = try other.start(try next.start()).get()
  let read = try other.start(try next.start()).get()
  #expect(try await other.readToEnd(read).end == .completed)
  _ = try other.requests.cancel(ModelRequests.text(of: read), by: Fleet.laptop).get()
  #expect(throws: Never.self) { try other.start(try next.start()).get() }
  #expect(other.start(try next.start()) == .failure(.overCapacity))
}

// MARK: Retention

/// The replies read to their end are kept for a read again within `model_retained_bytes`: past it the first kept is
/// let go first, counted in `model_replies_evicted_total` and logged `model_reply_evicted`, and a read of it gives the
/// end and the length alone, as of a reply let go. Those kept give the same bytes and end again.
@Test(.timeLimit(.minutes(1))) func theRetainedRepliesKeepToTheirBytesTheFirstKeptGoingFirst() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  (settings.modelReplyMaxBytes, settings.modelRetainedBytes) = (1 << 20, 1 << 20)
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport((0..<5).map { _ in large() }))
  var ids: [UUID] = []
  var replies: [UUID: (bytes: Data, upstream: UpstreamHead?, end: ModelRequestEnd)] = [:]
  for _ in 0..<5 {
    let id = try gateway.start(try scene.start()).get()
    replies[id] = try await gateway.readToEnd(id)
    ids.append(id)
  }
  // Three of 300 KiB fit in 1 MiB, and four do not.
  for id in ids.prefix(2) {
    #expect(try await read(id, on: gateway) == endAlone(.completed, length: 300 << 10))
  }
  for id in ids.suffix(3) {
    let (again, kept) = (try await gateway.readToEnd(id), try #require(replies[id]))
    #expect(again.bytes == kept.bytes && again.upstream == kept.upstream && again.end == kept.end)
  }
  #expect(gateway.metrics.series(MetricCatalog.modelRepliesEvictedTotal) == [[:]: 2])
  #expect(
    scene.log.entries("model_reply_evicted").map { $0.metadata["request_id"]?.description }
      == ids.prefix(2).map {
        ModelRequests.text(of: $0)
      })
  #expect(scene.log.entries("model_reply_evicted").allSatisfy { $0.metadata["bytes"] == "\(300 << 10)" })
}

/// Eviction is fair: it takes first from the identity whose kept replies count the most, so one identity reading
/// many replies to their end never lets go of another's single reply, even one kept before all of its.
@Test(.timeLimit(.minutes(1))) func oneIdentityFloodingKeepsAnothersReply() async throws {
  let scene = try GatewayScene()
  var settings = GatewaySettings()
  (settings.modelReplyMaxBytes, settings.modelRetainedBytes) = (1 << 20, 1 << 20)
  let gateway = try scene.gateway(
    on: try scene.enrolled(), settings: settings, transport: FakeTransport((0..<5).map { _ in large() }))
  let phones = try gateway.start(try scene.start(by: Fleet.phone), by: Fleet.phone).get()
  let phoneReply = try await gateway.readToEnd(phones, by: Fleet.phone)
  var laptops: [UUID] = []
  for _ in 0..<4 {
    let id = try gateway.start(try scene.start()).get()
    _ = try await gateway.readToEnd(id)
    laptops.append(id)
  }
  let again = try await gateway.readToEnd(phones, by: Fleet.phone)
  #expect(again.bytes == phoneReply.bytes && again.end == phoneReply.end)
  for id in laptops.prefix(2) {
    #expect(try await read(id, on: gateway) == endAlone(.completed, length: 300 << 10))
  }
  #expect(try await read(laptops[3], on: gateway).bytes.count == ModelRequests.readMaximum)
}

/// `model_retained_bytes` is 64 MiB by default, and from one reply's most, `model_reply_max_bytes`, so any reply can be
/// kept, to 1 GiB; outside that it is refused at load, by its name and that range.
@Test(.timeLimit(.minutes(1))) func theRetainedBytesAreNeverLessThanOneReply() throws {
  #expect(GatewaySettings().modelRetainedBytes == 64 << 20)
  #expect(GatewaySettings().modelRetainedRange == (32 << 20)...(1 << 30))
  let mosts: [Int64] = [1 << 20, 32 << 20, 128 << 20]
  for most in mosts {
    var settings = GatewaySettings()
    settings.modelReplyMaxBytes = most
    settings.modelRetainedBytes = most
    #expect(throws: Never.self) { try settings.validate() }
    #expect(settings.modelRetainedRange.lowerBound == most)
    for value: Int64 in [most - 1, (1 << 30) + 1] {
      settings.modelRetainedBytes = value
      #expect(
        throws: GatewaySettingOutOfRange(
          name: GatewaySettings.modelRetainedName, value: value, range: most...(1 << 30))
      ) { try settings.validate() }
    }
  }
}

// MARK: Turns

/// Reads take their turns in the order they came, each answer at least 250 ms after the one before; one with no read
/// ahead of it has its turn however short its own wait, and one behind another gives up at the later of its wait and
/// 250 ms after the answer before it came.
@Test(.timeLimit(.minutes(1))) func readsTakeTheirTurnsInOrderWithinTheirBound() {
  let start = ContinuousClock.now
  let spacing = ModelRequests.readSpacing
  func at(_ milliseconds: Int) -> ContinuousClock.Instant { start + .milliseconds(milliseconds) }
  var turns = ReadTurns()
  let first = turns.join(waitingUntil: at(5_000))
  let second = turns.join(waitingUntil: at(5_000))
  let third = turns.join(waitingUntil: at(5_000))
  #expect(turns.step(first, at: at(0)) == .answer)
  #expect(turns.step(third, at: at(250)) == .wait(until: at(250) + ModelRequests.pollInterval))
  #expect(turns.step(second, at: at(100)) == .wait(until: at(0) + spacing))
  #expect(turns.step(second, at: at(250)) == .answer)
  #expect(turns.step(third, at: at(260)) == .wait(until: at(500)))
  #expect(turns.step(third, at: at(500)) == .answer)
  // Alone, with no wait of its own: held until the spacing has passed, then answered.
  let alone = turns.join(waitingUntil: at(510))
  #expect(turns.step(alone, at: at(510)) == .wait(until: at(750)))
  #expect(turns.step(alone, at: at(750)) == .answer)
  // Two with no wait of their own: the second gives up as the first answers.
  let ahead = turns.join(waitingUntil: at(800))
  let behind = turns.join(waitingUntil: at(800))
  #expect(turns.step(behind, at: at(800)) == .wait(until: at(1_000)))
  #expect(turns.step(ahead, at: at(1_000)) == .answer)
  #expect(turns.step(behind, at: at(1_000)) == .giveUp)
  // One behind two others gives up at its bound, 250 ms after the answer before it came, while the first in line
  // still waits for its turn.
  let (firstOfThree, secondOfThree, lastOfThree) = (
    turns.join(waitingUntil: at(1_100)), turns.join(waitingUntil: at(5_000)),
    turns.join(waitingUntil: at(1_100))
  )
  #expect(turns.step(lastOfThree, at: at(1_200)) == .wait(until: at(1_250)))
  #expect(turns.step(lastOfThree, at: at(1_250)) == .giveUp)
  #expect(turns.step(firstOfThree, at: at(1_250)) == .answer)
  #expect(turns.step(secondOfThree, at: at(1_500)) == .answer)
  // One that left gives nobody its place: the next has its turn as if it never came.
  let leaving = turns.join(waitingUntil: at(5_000))
  let next = turns.join(waitingUntil: at(5_000))
  turns.leave(leaving)
  #expect(turns.step(next, at: at(1_750)) == .answer)
}

// MARK: Ends unrecorded

/// An end the row cannot record is logged `model_request_end_unrecorded` once, with its end, and given to reads
/// meanwhile, also once a cancel lets go of the reply, before any sweep: never `running` with no bytes. Each sweep
/// records it again, and once one does the row holds the end and the length, `model_request_ended` is logged once, and
/// its settlement is counted once.
@Test(.timeLimit(.minutes(1))) func anEndTheRowCouldNotRecordIsGivenAndRecordedAgain() async throws {
  let scene = try GatewayScene()
  let gateway = try scene.gateway(on: try scene.enrolled(), transport: FakeTransport([completedReply]))
  try gateway.database.withConnection {
    try $0.execute(
      "CREATE TEMP TRIGGER fault BEFORE UPDATE ON model_requests BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  let id = try gateway.start(try scene.start()).get()
  let text = ModelRequests.text(of: id)
  for _ in 0..<500 where scene.log.entries("model_request_end_unrecorded").isEmpty {
    try await Task.sleep(for: .milliseconds(5))
  }
  #expect(
    scene.log.entries("model_request_end_unrecorded").map { $0.metadata["end"]?.description } == ["completed"]
  )
  #expect(try gateway.row(id)?.state == "running")
  #expect(try await gateway.readToEnd(id).end == .completed)
  _ = try gateway.requests.cancel(text, by: Fleet.laptop).get()
  #expect(try await read(id, on: gateway) == endAlone(.completed, length: 24))
  gateway.requests.sweep()
  #expect(try await read(id, on: gateway) == endAlone(.completed, length: 24))
  #expect(try gateway.row(id)?.state == "running")
  #expect(scene.log.entries("model_request_end_unrecorded").count == 1)
  #expect(gateway.metrics.series(MetricCatalog.modelSettlementsTotal).isEmpty)
  try gateway.database.withConnection { try $0.execute("DROP TRIGGER temp.fault") }
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == "completed")
  #expect(try gateway.row(id)?.length == 24)
  #expect(try await read(id, on: gateway) == endAlone(.completed, length: 24))
  gateway.requests.sweep()
  #expect(
    scene.log.entries("model_request_ended").filter { $0.metadata["request_id"]?.description == text }.map {
      $0.metadata["bytes"]?.description
    } == ["24"])
  #expect(scene.log.entries("model_request_end_unrecorded").count == 1)
  #expect(gateway.metrics.series(MetricCatalog.modelSettlementsTotal).values.reduce(0, +) == 1)
}

/// A running request canceled or abandoned while its row cannot record its end is warned
/// `model_request_end_unrecorded` once, though its provider's task asks to record the end again after the request was
/// let go, and a sweep records it again: once the task is done, and that sweep, one warning, with the end.
@Test(.timeLimit(.minutes(1)), arguments: [ModelRequestEnd.canceled, .abandoned])
func aRunningRequestEndedUnrecordedIsWarnedOnce(as end: ModelRequestEnd) async throws {
  let scene = try GatewayScene()
  let replies = Counter()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([], gate: Gate()),
    requestInterleaving: ModelRequests.Interleaving(afterReply: { replies.add() }))
  try gateway.database.withConnection {
    try $0.execute(
      "CREATE TEMP TRIGGER fault BEFORE UPDATE ON model_requests BEGIN SELECT RAISE(ABORT, 'injected'); END")
  }
  let id = try gateway.start(try scene.start()).get()
  while gateway.transport.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
  if end == .canceled {
    _ = try gateway.requests.cancel(ModelRequests.text(of: id), by: Fleet.laptop).get()
  } else {
    scene.clock.advance(by: TimeInterval(GatewaySettings().modelReplyAbandonSeconds))
    gateway.requests.sweep()
  }
  while replies.count == 0 { try await Task.sleep(for: .milliseconds(1)) }
  gateway.requests.sweep()
  #expect(
    scene.log.entries("model_request_end_unrecorded").map { $0.metadata["end"]?.description } == [
      end.rawValue
    ])
  #expect(try gateway.row(id)?.state == "running")
  #expect(try await read(id, on: gateway) == endAlone(end, length: 0))
  try gateway.database.withConnection { try $0.execute("DROP TRIGGER temp.fault") }
  gateway.requests.sweep()
  #expect(try gateway.row(id)?.state == end.rawValue)
  #expect(scene.log.entries("model_request_end_unrecorded").count == 1)
}

// MARK: Lengths

/// The reply's length comes with its end: after a normal end, from the row once the reply is let go, and after a
/// restart for a request that ended before it. A request a restart ended has none recorded, and none is given.
@Test(.timeLimit(.minutes(1))) func theLengthSurvivesALetGoAndARestart() async throws {
  let scene = try GatewayScene()
  let database = try scene.enrolled()
  let gate = Gate()
  defer { gate.open() }
  let first = try scene.gateway(on: database, transport: FakeTransport([completedReply]))
  let ended = try first.start(try scene.start()).get()
  #expect(try await first.readToEnd(ended).end == .completed)
  let atTheEnd = try await read(ended, from: 24, on: first)
  #expect(atTheEnd.bytes.isEmpty && atTheEnd.end == .completed && atTheEnd.length == 24)
  let second = try scene.gateway(on: database, transport: FakeTransport([], gate: gate))
  let cut = try second.start(try scene.start()).get()
  let restarted = try scene.gateway(on: database, transport: FakeTransport([]))
  #expect(try await read(ended, on: restarted) == endAlone(.completed, length: 24))
  #expect(try await read(cut, on: restarted) == endAlone(.shutdown, length: nil))
  #expect(try restarted.row(cut)?.length == nil)
}

/// The API's end carries the length when it is known, and leaves it out, never 0, when it is not.
@Test(.timeLimit(.minutes(1))) func anUnknownLengthIsLeftOutOfTheEnd() throws {
  let known = GatewayAPI.stream(endAlone(.completed, length: 3, from: 3))
  let unknown = GatewayAPI.stream(endAlone(.shutdown, length: nil))
  let empty = GatewayAPI.stream(endAlone(.credentialRefused, length: 0))
  #expect(known.end?.length == 3)
  #expect(unknown.end?.length == nil)
  #expect(empty.end?.length == 0)
  let encoder = JSONEncoder()
  encoder.outputFormatting = .sortedKeys
  #expect(
    String(decoding: try encoder.encode(unknown.end), as: UTF8.self) == #"{"state":"shutdown"}"#)
  #expect(
    String(decoding: try encoder.encode(known.end), as: UTF8.self) == #"{"length":3,"state":"completed"}"#)
}

// MARK: Between the checks and the send

/// A roster adopted after a start's grant was evaluated, before its request is held, that ends the peer's grant ends
/// the request `grant_ended` as it would be held, and its provider request is never sent.
@Test(.timeLimit(.minutes(1))) func aRevocationRacingAStartEndsItUnsent() async throws {
  let scene = try GatewayScene()
  let point = Point()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply]),
    requestInterleaving: point.interleaving)
  let revoked = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
    }
  }
  let delivered = DeliveredRosters(
    rosters: [revoked.encoded], rosterVersion: revoked.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: revoked))
  point.set { [roster = gateway.roster] in _ = try? roster.receive(delivered) }
  let id = try gateway.start(try scene.start()).get()
  #expect(try gateway.row(id)?.state == "grant_ended")
  try await Task.sleep(for: .milliseconds(20))
  #expect(gateway.transport.requests.isEmpty)
  #expect(
    await gateway.requests.read(ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop)
      == .failure(.denied(.permissionNotGranted)))
}

/// A revocation adopted after a start's send read the roster, before it held the request, ends it `grant_ended`,
/// never sent: its task reads the roster again before it sends.
@Test(.timeLimit(.minutes(1))) func aRevocationAsAStartIsHeldEndsItUnsent() async throws {
  let scene = try GatewayScene()
  let point = Point()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply]),
    requestInterleaving: point.beforeHold)
  let revoked = try scene.fleet.successor(of: scene.roster) { document in
    for index in document.identities.indices where document.identities[index].id == Fleet.laptop {
      document.identities[index].bindings.removeAll { $0.role == "model-user" }
    }
  }
  let delivered = DeliveredRosters(
    rosters: [revoked.encoded], rosterVersion: revoked.rosterVersion,
    checkpoint: try scene.fleet.checkpoint(of: revoked))
  point.set { [roster = gateway.roster] in _ = try? roster.receive(delivered) }
  let id = try gateway.start(try scene.start()).get()
  #expect(try await gateway.ended(id) == "grant_ended")
  try await Task.sleep(for: .milliseconds(20))
  #expect(gateway.transport.requests.isEmpty)
  #expect(
    await gateway.requests.read(ModelRequests.text(of: id), from: 0, waiting: 0, by: Fleet.laptop)
      == .failure(.denied(.permissionNotGranted)))
}

/// A gateway that leaves serving, or stops, after a start took its place and before its request is held ends the
/// request `shutdown`, never sent, and takes no start after.
@Test(.timeLimit(.minutes(1)), arguments: [ModelRequests.Teardown.standingEnded, .stopped])
func aTeardownRacingAStartEndsItUnsent(reason: ModelRequests.Teardown) async throws {
  let scene = try GatewayScene()
  let point = Point()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply]),
    requestInterleaving: point.interleaving)
  point.set { [requests = gateway.requests] in requests.endAll(because: reason) }
  let id = try gateway.start(try scene.start()).get()
  #expect(try gateway.row(id)?.state == "shutdown")
  try await Task.sleep(for: .milliseconds(20))
  #expect(gateway.transport.requests.isEmpty)
  #expect(try await read(id, on: gateway) == endAlone(.shutdown, length: 0))
  #expect(gateway.start(try scene.start()) == .failure(.sessionUnavailable))
}

/// Two copies of one start at once, both checked before either is committed, are both answered its id: the one
/// committed second finds the first's record, and is answered as the repeat it is. The provider request is sent once.
@Test(.timeLimit(.minutes(1))) func twoCopiesOfAStartAtOnceAreBothAnsweredItsID() async throws {
  let scene = try GatewayScene()
  let point = Point()
  let gateway = try scene.gateway(
    on: try scene.enrolled(), transport: FakeTransport([completedReply]),
    requestInterleaving: point.interleaving)
  let start = try scene.start()
  let inner = Mutex<Result<UUID, GatewayProblem>?>(nil)
  point.set { [requests = gateway.requests] in
    let answer = requests.start(start, version: allowedVersion, betas: [], by: Fleet.laptop)
    inner.withLock { $0 = answer }
  }
  let outer = gateway.start(start)
  let id = try outer.get()
  #expect(inner.withLock { $0 } == .success(id))
  #expect(try await gateway.readToEnd(id).end == .completed)
  #expect(gateway.transport.requests.count == 1)
  #expect(try gateway.recorded == [1, 1])
}

import CerebryteMetrics
import CerebryteProtocol
import CerebryteSession
import CerebryteSessionServer
import Foundation
import Synchronization

// The gateway's side of the exchanges its link to the coordinator carries (docs/spec/link.md): each hello and frame
// the coordinator forwards answered through the gateway's sessions, each end of a session the link has to know of
// told on it, and each session the link owed an answer ended as the link ends. What carries the link's bytes is the
// link's connection; this holds no socket, and closes nothing itself: what breaks the link's rules is answered as an
// outcome for the connection to act on.

/// Writes the link messages the gateway sends on one link, each in turn, in the order given.
protocol RoutedLinkWriter: Sendable {
  /// Writes `message`. `written` is called once: true once the message is written whole, false when the link ended
  /// before it was.
  func write(_ message: LinkMessage, written: @escaping @Sendable (Bool) -> Void)
}

/// What a message the coordinator sent on the link came to.
enum RoutedRead: Equatable, Sendable {
  /// A hello or a frame taken: its answer is written once its handler has given it.
  case taken
  /// A hello or a frame that found every place under `link_exchanges_in_flight` taken: answered at once with 503
  /// `responder_unavailable`, nothing done.
  case refusedFull
  /// A hello whose origin byte is neither origin: answered at once with 400 `invalid_body`, and the link stays open.
  case refusedOrigin
  /// An `ended` that ended the gateway's copy of the session it names.
  case ended
  /// An `ended` for a session the gateway does not hold: to count, and nothing else.
  case unknownSession
  /// The link is to be closed, for this reason; nothing of the message was taken.
  case close(RoutedClose)
  /// The link had ended: nothing of it was read.
  case linkEnded
}

/// Why the gateway closes its link, each with the code it closes with: the one place that code is held.
enum RoutedClose: Equatable, Sendable {
  /// A message that breaks the link's rules: `1002`.
  case protocolError
  /// The coordinator goes on sending while the answers the gateway gave at once go unwritten, as when it does not
  /// read them: `1008`.
  case answersUnwritten

  var code: LinkCloseCode {
    switch self {
    case .protocolError: .protocolError
    case .answersUnwritten: .refused
    }
  }
}

/// The routed sessions the gateway answers over its link, from one link to the next: each accepted session's hello
/// request id and origin, held while the session is, and the exchanges of the link held now.
///
/// - **Exchanges.** Each hello and frame has a request id of its own, which increases strictly on a link: one that does
///   not is a protocol error, `1002`. A hello is answered through ``GatewaySessions/openSession(_:from:)`` with its
///   accept or its Problem, and a frame through ``GatewaySessions/exchange(_:from:)`` with 200 and the frame it gives,
///   204 with no body for none, or its Problem. A frame carries no origin: it is the origin of its session's hello,
///   `direct` for a session the link never opened, which the table then does not find.
/// - **In flight.** An exchange is in flight from when it is read until its answer is written whole: the link's count
///   starts after the coordinator's and stops before it. One that finds every place under `link_exchanges_in_flight`
///   taken is answered at once with 503 `responder_unavailable` and nothing done, as the coordinator passes it back:
///   a hello so answered was never held, and a frame never opened. The link is not closed for it. An answer given at
///   once is still written in turn, so those unwritten are bounded too, on top of the exchanges in flight: while
///   ``answersAtOnceUnwritten`` of them are, the next hello or frame is not taken and the link is to be closed,
///   ``RoutedClose/answersUnwritten``, so neither grows on its own.
/// - **Order.** The frames of one session are opened in the order they were read, each once the one before it is
///   opened, not answered; the frames of other sessions do not wait for them.
/// - **Ends.** Each end of a session the table makes is told in an `ended`, under its hello's request id, after the
///   answer to every exchange of the session in flight is written, unless it is one the gateway does not tell:
///   ``endReason(for:)``. One of a session the link never accepted, or no longer holds, is told nothing. A frame of the
///   session read as its `ended` is written can be answered after it, even at once: the coordinator, which waits for
///   that answer no longer, ignores it (docs/spec/link.md, "Link drops"). An `ended` from the coordinator ends the
///   gateway's copy and is told nothing back. It frees the places of the session's exchanges whose answers are not yet
///   handed to the link, which are then not written, and cancels their handlers; an answer handed over is written, and
///   holds its place until it is.
///   One of a reason only the gateway sends is a protocol error. A change of the standing judged as a request is
///   answered is told only once that answer is written, and its session's `ended` with it handed to the link, or once
///   it cannot be, so the close of the link the change brings comes after them; and after the link's close wait at the
///   latest, so a coordinator that stops reading does not hold the link open until its silence limit.
/// - **Drops.** As a link ends, every session with an exchange read on it whose answer was not written whole ends,
///   `link_closed`, and nothing is sent; every other session goes on over the next link. A frame answered at once
///   still names its session, so one whose answer is not written whole as its link ends ends its session too. The
///   handlers still answering its frames are canceled, so a model read stops with its link.
/// - **One for the gateway.** It observes the sessions' ends, which are observed once, so a gateway holds one, from
///   one link to the next, and each link is carried through ``open(_:)``, once for that link.
/// - **Locks.** Its lock is taken before the session table's, never after: what it asks of the table under its lock,
///   whether a session is held, takes the table's lock in turn, and the table tells its ends with its own let go.
///
/// It counts the exchanges it takes, those it answers at once, and the ends told either way, in the
/// `model_link_*` families (docs/operations.md, "Gateway metrics").
final class RoutedExchanges: Sendable {
  /// Points where a test runs something of its own, to fix the order of what would otherwise race; nothing outside the
  /// tests sets one.
  struct Interleaving: Sendable {
    /// After a hello opened its session in the table, before the session is held here.
    var afterOpened: @Sendable (SessionID) -> Void = { _ in }
    /// After a frame's handler gave its answer, before the answer is handed to the link.
    var beforeAnswering: @Sendable () -> Void = {}
  }

  /// A link the exchanges are carried on: the one held now, or one that has ended.
  struct Link: Sendable {
    fileprivate let generation: UInt64
    private let exchanges: RoutedExchanges

    fileprivate init(_ generation: UInt64, of exchanges: RoutedExchanges) {
      self.generation = generation
      self.exchanges = exchanges
    }

    /// Takes a hello the coordinator forwarded.
    func hello(requestID: UInt64, origin: LinkOrigin, sessionHello: Data) -> RoutedRead {
      exchanges.hello(requestID: requestID, origin: origin, sessionHello: sessionHello, on: generation)
    }

    /// Takes a hello whose origin byte the codec refused (``LinkMessageError/unknownOrigin(requestID:)``).
    func helloOfUnknownOrigin(requestID: UInt64) -> RoutedRead {
      exchanges.refuseOrigin(requestID: requestID, on: generation)
    }

    /// Takes a frame the coordinator forwarded.
    func frame(requestID: UInt64, _ frame: Data) -> RoutedRead {
      exchanges.frame(requestID: requestID, frame, on: generation)
    }

    /// Takes an `ended` the coordinator sent.
    func ended(sessionID: Data, reason: String) -> RoutedRead {
      exchanges.ended(sessionID: sessionID, reason: reason, on: generation)
    }

    /// The link ended, whatever ended it: ends each session it owed an answer, and answers how many ended.
    @discardableResult
    func end() -> Int { exchanges.end(generation) }
  }

  /// Where an accepted session's `ended` goes, and what its frames are taken from.
  private struct Accepted {
    let helloRequestID: UInt64
    let origin: RequestOrigin
  }

  /// A hello or frame read on the link whose answer is not yet written whole.
  private struct Exchange {
    let kind: LinkExchangeKindLabel
    /// Its session: a frame's from its header, a hello's once the table holds it; nil before, or for none.
    var session: SessionID?
    /// Whether it takes a place under `link_exchanges_in_flight`: not one answered at once.
    let counted: Bool
    /// Whether its answer was handed to the link to write: from then on it is written, whatever ends its session.
    var handedOver: Bool
  }

  /// A frame taken whose session has not opened it yet.
  private struct Unopened {
    let frame: Data
    let requestID: UInt64
    let generation: UInt64
  }

  private struct HeldLink {
    let generation: UInt64
    let writer: any RoutedLinkWriter
    var lastRequestID: UInt64 = 0
    var exchanges: [UInt64: Exchange] = [:]
    var inFlight = 0
    /// The answers given at once not yet written whole.
    var atOnce = 0
    /// The `ended` of each session that waits for the answers of its exchanges in flight.
    var heldEnds: [SessionID: LinkMessage] = [:]
    /// The handler answering each frame taken whose answer is not yet handed over: canceled once no answer of it can
    /// be written, so a model read stops with its link.
    var handlers: [UInt64: Task<Void, Never>] = [:]

    func hasExchange(of session: SessionID) -> Bool { exchanges.values.contains { $0.session == session } }
  }

  private struct State {
    var accepted: [SessionID: Accepted] = [:]
    var link: HeldLink?
    var generations: UInt64 = 0
    /// Each session's frames taken and not yet opened, in the order they were read: held while one of them is
    /// being opened.
    var unopened: [SessionID: [Unopened]] = [:]
  }

  /// The answer to an exchange that finds every place taken. One place to change it.
  static let full = GatewayProblem.session(.responderUnavailable)

  /// The answers given at once that may wait to be written, on top of the exchanges in flight: the most exchanges
  /// any coordinator may hold in flight on a link, whatever the gateway's own limit. The coordinator counts each
  /// such answer in flight until it reads it, so one that keeps to its own limit never has more of them unwritten,
  /// however few places the gateway has; one past it is not reading its answers.
  static let answersAtOnceUnwritten = Int(CerebryteProtocol.Link.exchangesInFlightRange.upperBound)

  private let sessions: GatewaySessions
  private let exchangesInFlight: Int
  private let metrics: MetricRegistry
  private let interleaving: Interleaving
  private let timer: LinkTimer
  private let closeWait: Duration
  private let state = Mutex(State())

  /// Observes the ends of `sessions`' table, which only one may: one for the gateway.
  ///
  /// - Parameters:
  ///   - timer: what the wait for an answer that carries a change of the standing sleeps by.
  ///   - closeWait: the longest that change waits for its answer to be written: the link's own close wait.
  init(
    sessions: GatewaySessions, settings: GatewaySettings, metrics: MetricRegistry, timer: LinkTimer,
    closeWait: Duration, interleaving: Interleaving = Interleaving()
  ) {
    self.sessions = sessions
    exchangesInFlight = Int(settings.linkExchangesInFlight)
    self.metrics = metrics
    self.timer = timer
    self.closeWait = closeWait
    self.interleaving = interleaving
    sessions.observeEnds { [weak self] in self?.sessionsEnded($0) }
  }

  /// Carries the exchanges on a new link that writes through `writer`, from now on: called once for each link, on
  /// this one for the gateway, which carries its sessions from one link to the next. A link held before is ended
  /// first, as ``Link/end()`` ends it.
  func open(_ writer: any RoutedLinkWriter) -> Link {
    let (link, owed) = state.withLock { state in
      let owed = state.link.map { self.abandoned($0) }
      state.generations += 1
      state.link = HeldLink(generation: state.generations, writer: writer)
      return (Link(state.generations, of: self), owed)
    }
    endOwed(owed)
    return link
  }

  /// Whether a session the link accepted is held here: while it is, its `ended` is told and its frames find their
  /// origin.
  func isAccepted(_ id: SessionID) -> Bool { state.withLock { $0.accepted[id] != nil } }

  /// What the gateway tells the coordinator in an `ended` for a session its table ended for `reason`; nil for none.
  /// It never tells its own eviction, since `evicted` is the coordinator's, or its stop, after which it closes the
  /// link; and as neither side does, it tells no end of a pending session at its wait limit (docs/spec/link.md, "Link
  /// drops"). Nor does it tell an end the link made, as it dropped or as the coordinator ended the session. The
  /// coordinator's own reasons never come from the gateway's table.
  static func endReason(for reason: SessionCloseReason) -> LinkEndReason? {
    switch reason {
    case .peerClosed: .peerClosed
    case .idle: .idle
    case .maximumAge: .aged
    case .rosterEntryChanged, .epochChanged, .responderNotServing: .rosterChanged
    case .frameRejected: .frameRejected
    case .frameLimit: .frameLimit
    case .sealingFailed, .exchangeAbandoned: .closed
    case .evicted, .shutdown, .pendingExpired, .linkClosed, .listenerEnded, .clockReset, .answerLost,
      .responderEnded:
      nil
    }
  }

  // MARK: Exchanges

  /// What a hello or frame read as `requestID` takes: the place it is answered from, or the outcome it comes to now.
  private enum Admission {
    case taken(any RoutedLinkWriter)
    case answerAtOnce(any RoutedLinkWriter)
    case refused(RoutedRead)
  }

  /// Holds the exchange `requestID` on link `generation`, a `kind` of `session`, in a place under the limit when one
  /// is free.
  private func admit(
    _ requestID: UInt64, _ kind: LinkExchangeKindLabel, of session: SessionID?, on generation: UInt64,
    counted: Bool = true
  ) -> Admission {
    state.withLock { state in
      guard var link = state.link, link.generation == generation else { return .refused(.linkEnded) }
      guard requestID > link.lastRequestID else { return .refused(.close(.protocolError)) }
      let placed = counted && link.inFlight < exchangesInFlight
      guard placed || link.atOnce < Self.answersAtOnceUnwritten else {
        return .refused(.close(.answersUnwritten))
      }
      link.lastRequestID = requestID
      // One answered at once is handed over as it is taken.
      link.exchanges[requestID] = Exchange(kind: kind, session: session, counted: placed, handedOver: !placed)
      if placed {
        link.inFlight += 1
        gaugeInFlight(link)
      } else {
        link.atOnce += 1
      }
      state.link = link
      return placed ? .taken(link.writer) : .answerAtOnce(link.writer)
    }
  }

  private func hello(
    requestID: UInt64, origin: LinkOrigin, sessionHello: Data, on generation: UInt64
  ) -> RoutedRead {
    switch admit(requestID, .hello, of: nil, on: generation) {
    case .refused(let outcome): return outcome
    case .answerAtOnce(let writer):
      refused(.full)
      write(.accept(requestID: requestID, Self.reply(Self.full)), for: requestID, on: generation, to: writer)
      return .refusedFull
    case .taken:
      let origin = RequestOrigin(origin)
      Task { self.serveHello(sessionHello, from: origin, as: requestID, on: generation) }
      return .taken
    }
  }

  private func refuseOrigin(requestID: UInt64, on generation: UInt64) -> RoutedRead {
    switch admit(requestID, .hello, of: nil, on: generation, counted: false) {
    case .refused(let outcome): return outcome
    case .taken(let writer), .answerAtOnce(let writer):
      refused(.unknownOrigin)
      let refusal = GatewayProblem.invalidBody(detail: "unknown_origin")
      write(.accept(requestID: requestID, Self.reply(refusal)), for: requestID, on: generation, to: writer)
      return .refusedOrigin
    }
  }

  /// Opens the session of a hello taken, holds it here once the table holds it, and writes its accept. A link that
  /// ended meanwhile owed its accept, so its session ends.
  private func serveHello(
    _ hello: Data, from origin: RequestOrigin, as requestID: UInt64, on generation: UInt64
  ) {
    let reply: LinkReply
    var opened: SessionID?
    do {
      let (id, accept) = try sessions.openSession(hello, from: origin)
      interleaving.afterOpened(id)
      opened = id
      reply = LinkReply(status: 200, body: accept)
    } catch {
      reply = Self.reply(error)
    }
    let writer = state.withLock { state -> (any RoutedLinkWriter)? in
      guard var link = state.link, link.generation == generation, link.exchanges[requestID] != nil else {
        return nil
      }
      if let opened {
        // Its exchange names it before it is held, so an end told from here on waits for its accept.
        link.exchanges[requestID]?.session = opened
        state.accepted[opened] = Accepted(helloRequestID: requestID, origin: origin)
      }
      link.exchanges[requestID]?.handedOver = true
      state.link = link
      return link.writer
    }
    guard let writer else {
      if let opened { sessions.store.end(opened, .linkClosed) }
      return
    }
    // An end of the session before it was held here was told to no one: it is let go.
    if let opened { forgetUnlessHeld(opened) }
    write(.accept(requestID: requestID, reply), for: requestID, on: generation, to: writer)
  }

  private func frame(requestID: UInt64, _ frame: Data, on generation: UInt64) -> RoutedRead {
    let session = Frame.sessionID(of: frame)
    switch admit(requestID, .frame, of: session, on: generation) {
    case .refused(let outcome): return outcome
    case .answerAtOnce(let writer):
      refused(.full)
      write(.answer(requestID: requestID, Self.reply(Self.full)), for: requestID, on: generation, to: writer)
      return .refusedFull
    case .taken:
      let taken = Unopened(frame: frame, requestID: requestID, generation: generation)
      // A frame whose header names no session opens none, so it waits for no other.
      guard let session else {
        Task { self.openFrame(taken, of: nil) }
        return .taken
      }
      let first = state.withLock { state in
        let first = state.unopened[session] == nil
        state.unopened[session, default: []].append(taken)
        return first
      }
      if first { Task { self.openInOrder(of: session) } }
      return .taken
    }
  }

  /// Opens the frames of `session` taken, one at a time in the order they were read, until none waits.
  private func openInOrder(of session: SessionID) {
    while let next = nextUnopened(of: session) { openFrame(next, of: session) }
  }

  /// The next frame of `session` to open; nil once none waits, and the session's frames are opened as they come.
  private func nextUnopened(of session: SessionID) -> Unopened? {
    state.withLock { state in
      guard let next = state.unopened[session]?.first else {
        state.unopened[session] = nil
        return nil
      }
      state.unopened[session]?.removeFirst()
      return next
    }
  }

  /// Opens a frame taken through its session's origin while it is still owed an answer, and answers it: at once, or
  /// once its handler answers its request, which the session's next frame does not wait for.
  private func openFrame(_ taken: Unopened, of session: SessionID?) {
    let origin = state.withLock { state -> RequestOrigin? in
      guard let link = state.link, link.generation == taken.generation, link.exchanges[taken.requestID] != nil
      else { return nil }
      return session.flatMap { state.accepted[$0]?.origin } ?? .direct
    }
    guard let origin else { return }
    let received: Result<GatewaySessions.ReceivedFrame, GatewayProblem>
    do {
      received = .success(try sessions.receive(taken.frame, from: origin))
    } catch {
      received = .failure(error)
    }
    // The table tells no end of a pending session whose finish it refuses: one it no longer holds is let go here.
    if let session { forgetUnlessHeld(session) }
    switch received {
    case .failure(let problem):
      answer(taken, with: Self.reply(problem))
    case .success(.answered(let frame)):
      answer(taken, with: Self.reply(answering: frame))
    case .success(.request(let request, let exchange)):
      hold(
        Task {
          let reply: LinkReply
          var tellChange: (@Sendable () -> Void)?
          do throws(GatewayProblem) {
            let answered = try await self.sessions.answerTellingLater(request, in: exchange)
            reply = Self.reply(answering: answered.frame)
            tellChange = answered.tell
          } catch {
            reply = Self.reply(error)
          }
          self.interleaving.beforeAnswering()
          guard let tellChange else { return self.answer(taken, with: reply) }
          let told = Once(tellChange)
          let wait = Task {
            guard (try? await self.timer.sleep(self.closeWait)) != nil else { return }
            told.run()
          }
          self.answer(taken, with: reply) {
            wait.cancel()
            told.run()
          }
        }, answering: taken)
    }
  }

  /// Holds `handler` with the link of the frame it answers, while the frame is still owed its answer; one no longer
  /// owed is canceled at once.
  private func hold(_ handler: Task<Void, Never>, answering taken: Unopened) {
    let owed = state.withLock { state in
      guard var link = state.link, link.generation == taken.generation,
        link.exchanges[taken.requestID]?.handedOver == false
      else { return false }
      link.handlers[taken.requestID] = handler
      state.link = link
      return true
    }
    if !owed { handler.cancel() }
  }

  /// Writes `reply` to a frame taken, while it is still owed one, then runs `then`: once the reply and the `ended` it
  /// releases are handed to the link, or at once when no reply is written.
  private func answer(_ taken: Unopened, with reply: LinkReply, then: @escaping @Sendable () -> Void = {}) {
    let writer = state.withLock { state -> (any RoutedLinkWriter)? in
      guard var link = state.link, link.generation == taken.generation, link.exchanges[taken.requestID] != nil
      else { return nil }
      link.exchanges[taken.requestID]?.handedOver = true
      link.handlers[taken.requestID] = nil
      state.link = link
      return link.writer
    }
    guard let writer else { return then() }
    write(
      .answer(requestID: taken.requestID, reply), for: taken.requestID, on: taken.generation, to: writer,
      then: then)
  }

  /// Writes the answer to exchange `requestID`, which is in flight until it is written whole, then runs `then`, once
  /// the answer is written, and the `ended` it releases handed to the link, or once it cannot be.
  private func write(
    _ answer: LinkMessage, for requestID: UInt64, on generation: UInt64, to writer: any RoutedLinkWriter,
    then: @escaping @Sendable () -> Void = {}
  ) {
    writer.write(answer) { written in
      // One not written whole is still owed: the link's end ends its session.
      if written { self.answered(requestID, on: generation) }
      then()
    }
  }

  /// Exchange `requestID` was answered: its place is free, and its session's `ended`, held for it, is written once no
  /// other exchange of the session is in flight.
  private func answered(_ requestID: UInt64, on generation: UInt64) {
    let release = state.withLock { state -> (LinkMessage, any RoutedLinkWriter)? in
      guard var link = state.link, link.generation == generation,
        let exchange = link.exchanges.removeValue(forKey: requestID)
      else { return nil }
      if exchange.counted {
        link.inFlight -= 1
        gaugeInFlight(link)
        metrics.increment(
          MetricCatalog.modelLinkExchangesTotal,
          labels: [LabelValue(exchange.kind), LabelValue(ModelLinkExchangeResult.answered)])
      } else {
        link.atOnce -= 1
      }
      var release: (LinkMessage, any RoutedLinkWriter)?
      if let session = exchange.session, !link.hasExchange(of: session),
        let ended = link.heldEnds.removeValue(forKey: session)
      {
        release = (ended, link.writer)
      }
      state.link = link
      return release
    }
    if let (ended, writer) = release { tell(ended, to: writer) }
  }

  // MARK: Ends

  /// Tells the link each end of a session it accepted, as ``endReason(for:)`` says, once the answers of its
  /// exchanges in flight are written; one it does not hold is told nothing.
  private func sessionsEnded(_ ends: [OwnEnd]) {
    let now = state.withLock { state -> [(LinkMessage, any RoutedLinkWriter)] in
      var now: [(LinkMessage, any RoutedLinkWriter)] = []
      for end in ends {
        guard let accepted = state.accepted.removeValue(forKey: end.sessionID),
          let reason = Self.endReason(for: end.reason), var link = state.link
        else { continue }
        let ended = LinkMessage.ended(
          requestID: accepted.helloRequestID, sessionID: end.sessionID.bytes, reason: reason.rawValue)
        if link.hasExchange(of: end.sessionID) {
          link.heldEnds[end.sessionID] = ended
          state.link = link
        } else {
          now.append((ended, link.writer))
        }
      }
      return now
    }
    // Written outside the lock: an answer to a frame of the session taken meanwhile may come after it, and is ignored.
    for (ended, writer) in now { tell(ended, to: writer) }
  }

  /// Writes the gateway's `ended`, counted by its reason.
  private func tell(_ ended: LinkMessage, to writer: any RoutedLinkWriter) {
    if case .ended(_, _, let reason) = ended {
      metrics.increment(MetricCatalog.modelLinkEndsSentTotal, labels: [LabelValue(LinkEndLabel(reason))])
    }
    writer.write(ended) { _ in }
  }

  /// Lets go of session `id` here, as one no longer held; one let go already is no matter.
  private func forget(_ id: SessionID) { state.withLock { _ = $0.accepted.removeValue(forKey: id) } }

  /// Lets go of session `id` here unless the table still holds it, as one whose end the table told no one: asked and
  /// let go under one lock, the table's taken inside this one's. An end the table made and has not yet told, as it
  /// tells its ends with its own lock let go, may still find the session let go and be told to no one: the coordinator
  /// then learns of it by `session_unknown` at the session's next frame.
  private func forgetUnlessHeld(_ id: SessionID) {
    state.withLock { state in
      if !sessions.store.holds(id) { state.accepted[id] = nil }
    }
  }

  /// The coordinator ended session `sessionID`, for `reason`: the gateway's copy ends, nothing is told back, and its
  /// exchanges whose answers are not handed over free their places, their answers not written, and its end held for
  /// them is not written, whether the table still held it or had ended it first. An `ended` of a reason only the
  /// gateway sends breaks the link's rules.
  private func ended(sessionID: Data, reason: String, on generation: UInt64) -> RoutedRead {
    let current = state.withLock { $0.link?.generation == generation }
    guard current else { return .linkEnded }
    guard LinkEndReason.mayBeSent(reason, by: .listener) else { return .close(.protocolError) }
    metrics.increment(MetricCatalog.modelLinkEndsReceivedTotal, labels: [LabelValue(LinkEndLabel(reason))])
    guard let id = SessionID(bytes: sessionID) else { return unknownSession() }
    // Let go first, so the end the table tells is told nothing back.
    forget(id)
    let ended = sessions.store.end(id, .listenerEnded, listenerReason: reason)
    // Held or not, as when the table ended it first, the coordinator waits for no answer of it, and for no end.
    let handlers = state.withLock { state -> [Task<Void, Never>] in
      guard var link = state.link, link.generation == generation else { return [] }
      var handlers: [Task<Void, Never>] = []
      // One not handed over took a place, as every one answered at once is handed over as it is taken.
      for (requestID, exchange) in link.exchanges where exchange.session == id && !exchange.handedOver {
        link.exchanges[requestID] = nil
        link.inFlight -= 1
        if let handler = link.handlers.removeValue(forKey: requestID) { handlers.append(handler) }
        metrics.increment(
          MetricCatalog.modelLinkExchangesTotal,
          labels: [LabelValue(exchange.kind), LabelValue(ModelLinkExchangeResult.ended)])
      }
      gaugeInFlight(link)
      link.heldEnds[id] = nil
      state.link = link
      return handlers
    }
    // Canceled outside the lock, as a handler's cancellation may run code of its own.
    for handler in handlers { handler.cancel() }
    return ended ? .ended : unknownSession()
  }

  /// An `ended` for a session the gateway does not hold: counted, and nothing else.
  private func unknownSession() -> RoutedRead {
    metrics.increment(MetricCatalog.modelLinkUnknownSessionEndsTotal)
    return .unknownSession
  }

  /// Ends link `generation`, when it is the one held: every session with an exchange of it whose answer was not
  /// written whole ends, `link_closed`, and nothing is sent. Answers how many ended.
  private func end(_ generation: UInt64) -> Int {
    let owed = state.withLock { state -> Abandoned? in
      guard let link = state.link, link.generation == generation else { return nil }
      state.link = nil
      return abandoned(link)
    }
    return endOwed(owed)
  }

  /// What a link leaves as it ends: the sessions it owes an answer, and the handlers of its frames still answering.
  private struct Abandoned {
    let owed: Set<SessionID>
    let handlers: [Task<Void, Never>]
  }

  /// What `link` leaves as it ends: the sessions it owes an answer, each with an exchange read on it whose answer was
  /// not written whole, and its handlers, to cancel. Its exchanges in flight are counted abandoned, and none is in
  /// flight any more.
  private func abandoned(_ link: HeldLink) -> Abandoned {
    for exchange in link.exchanges.values where exchange.counted {
      metrics.increment(
        MetricCatalog.modelLinkExchangesTotal,
        labels: [LabelValue(exchange.kind), LabelValue(ModelLinkExchangeResult.abandoned)])
    }
    metrics.set(MetricCatalog.modelLinkExchangesInFlight, to: 0)
    return Abandoned(
      owed: Set(link.exchanges.values.compactMap(\.session)), handlers: Array(link.handlers.values))
  }

  /// Sets the gauge of the exchanges in flight to `link`'s, the link held.
  private func gaugeInFlight(_ link: HeldLink) {
    metrics.set(MetricCatalog.modelLinkExchangesInFlight, to: Double(link.inFlight))
  }

  /// Counts an exchange answered at once, for `reason`.
  private func refused(_ reason: ModelLinkExchangeRefusal) {
    metrics.increment(MetricCatalog.modelLinkExchangeRefusalsTotal, labels: [LabelValue(reason)])
  }

  /// Cancels the handlers a link left, then ends each session it owed an answer, `link_closed`, outside the lock, and
  /// answers how many ended.
  @discardableResult
  private func endOwed(_ abandoned: Abandoned?) -> Int {
    guard let abandoned else { return 0 }
    for handler in abandoned.handlers { handler.cancel() }
    return abandoned.owed.count { sessions.store.end($0, .linkClosed) }
  }

  /// A frame given to send back as the gateway answers it on the link: 200 and the frame, or 204 and no body.
  private static func reply(answering frame: Data?) -> LinkReply {
    frame.map { LinkReply(status: 200, body: $0) } ?? LinkReply(status: 204, body: Data())
  }

  /// `problem` as the gateway answers it on the link: its status and its Problem.
  private static func reply(_ problem: GatewayProblem) -> LinkReply {
    let response = problem.sessionResponse
    return LinkReply(status: UInt16(response.status), body: response.body)
  }
}

extension RequestOrigin {
  init(_ origin: LinkOrigin) {
    switch origin {
    case .direct: self = .direct
    case .relay: self = .relay
    }
  }
}

extension LinkEndLabel {
  /// The label of an `ended`'s reason: its own, or `other` for one this party does not know.
  init(_ reason: String) { self = LinkEndLabel(rawValue: reason) ?? .other }
}

/// Runs what it holds once, whichever of those given it runs first.
private final class Once: Sendable {
  private let held: Mutex<(@Sendable () -> Void)?>

  init(_ run: @escaping @Sendable () -> Void) { held = Mutex(run) }

  func run() { held.withLock { $0.take() }?() }
}

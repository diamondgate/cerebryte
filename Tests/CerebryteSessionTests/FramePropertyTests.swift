import Foundation
import Testing

@testable import CerebryteSession

/// Any interleaving of genuine, dropped, repeated, altered, truncated, replayed and foreign frames either delivers
/// each side's messages in order, none skipped or repeated, or ends that side, which then opens nothing. Seeded, so a
/// failure repeats.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func anyInterleavingOfValidAndCorruptedFramesDeliversInOrderOrCloses() throws {
  let fleet = try SessionFleet()
  var random = SplitMix64(state: 0x5E55_10A5_F4A3_E000)
  let (stranger, strangerResponder) = try fleet.open()
  let foreign = try stranger.seal(SessionRequest(method: "GET", path: "/foreign"))
  _ = try strangerResponder.open(foreign)
  var delivered = 0
  var refused = 0

  for trial in 0..<60 {
    let (initiator, responder) = try fleet.open()
    var history: [Data] = []
    var requestsOpened = 0
    var responsesOpened = 0
    for exchange in 0..<8 {
      // A lost request or answer leaves the initiator waiting: it would open a new session.
      guard initiator.end == nil, responder.end == nil, requestsOpened == exchange,
        responsesOpened == exchange
      else { break }
      let request = SessionRequest(method: "GET", path: "/trial/\(trial)/\(exchange)")
      let frame = try initiator.seal(request)
      var answer: Data?
      for incoming in tamper(frame, history: history, foreign: foreign, using: &random) {
        do {
          guard case .request(let opened) = try responder.open(incoming) else {
            Issue.record("trial \(trial): a close no one sent")
            continue
          }
          #expect(opened.path == "/trial/\(trial)/\(requestsOpened)", "trial \(trial): out of order")
          requestsOpened += 1
          delivered += 1
          answer = try responder.seal(SessionResponse(status: 200 + requestsOpened))
        } catch {
          refused += 1
          #expect(responder.end != nil, "trial \(trial): open after \(error)")
        }
      }
      history.append(frame)
      guard let answer else { break }
      for incoming in tamper(answer, history: history, foreign: foreign, using: &random) {
        do {
          guard case .response(let opened) = try initiator.open(incoming) else {
            Issue.record("trial \(trial): a close no one sent")
            continue
          }
          responsesOpened += 1
          delivered += 1
          #expect(opened.status == 200 + responsesOpened, "trial \(trial): out of order")
        } catch {
          refused += 1
          #expect(initiator.end != nil, "trial \(trial): open after \(error)")
        }
      }
      history.append(answer)
    }
    // A side that ended stays ended.
    for frame in history {
      if let end = responder.end {
        #expect(throws: SessionFrameError.ended(end)) { try responder.open(frame) }
      }
      if let end = initiator.end {
        #expect(throws: SessionFrameError.ended(end)) { try initiator.open(frame) }
      }
    }
  }
  #expect(delivered > 100, "delivered \(delivered), refused \(refused)")
  #expect(refused > 30)
}

/// What a hostile carrier delivers in place of `frame`.
private func tamper(
  _ frame: Data, history: [Data], foreign: Data, using random: inout SplitMix64
) -> [Data] {
  switch Int.random(in: 0..<20, using: &random) {
  case 0: return []
  case 1: return [frame, frame]
  case 2:
    var flipped = frame
    flipped[Int.random(in: 0..<frame.count, using: &random)] ^= 1 << UInt8.random(in: 0..<8, using: &random)
    return [flipped]
  case 3: return [frame.prefix(Int.random(in: 0..<frame.count, using: &random))]
  case 4: return [history.randomElement(using: &random) ?? foreign, frame]
  case 5: return [foreign, frame]
  default: return [frame]
  }
}

/// A seeded generator (SplitMix64), so the property test is the same on every run.
struct SplitMix64: RandomNumberGenerator {
  var state: UInt64

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var mixed = state
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
    return mixed ^ (mixed >> 31)
  }
}

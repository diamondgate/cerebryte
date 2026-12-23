import Foundation
import Testing

@testable import CerebryteSession

/// Any interleaving of genuine, dropped, repeated, altered, truncated, replayed and foreign frames delivers each side's
/// messages in order, none skipped or repeated. None of those frames opens, so each is refused and changes nothing: no
/// side ends, and the genuine frame, sent once more where it was lost or altered, still opens. Seeded, so a failure
/// repeats.
@Test(.timeLimit(.minutes(1))) func anyInterleavingOfValidAndCorruptedFramesDeliversInOrderAndEndsNothing()
  throws
{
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
    for exchange in 0..<8 {
      let request = SessionRequest(method: "GET", path: "/trial/\(trial)/\(exchange)")
      let frame = try initiator.seal(request)
      var requestsOpened = 0
      for incoming in tamper(frame, history: history, foreign: foreign, using: &random) + [frame] {
        do {
          guard case .request(let opened) = try responder.open(incoming) else {
            Issue.record("trial \(trial): a close no one sent")
            continue
          }
          #expect(opened == request, "trial \(trial): out of order")
          requestsOpened += 1
        } catch {
          refused += 1
          #expect(responder.end == nil, "trial \(trial): ended by \(error)")
        }
      }
      #expect(requestsOpened == 1, "trial \(trial): request \(exchange) opened \(requestsOpened) times")
      let response = SessionResponse(status: 200 + exchange)
      let answer = try responder.seal(response)
      var responsesOpened = 0
      for incoming in tamper(answer, history: history + [frame], foreign: foreign, using: &random) + [answer]
      {
        do {
          guard case .response(let opened) = try initiator.open(incoming) else {
            Issue.record("trial \(trial): a close no one sent")
            continue
          }
          #expect(opened == response, "trial \(trial): out of order")
          responsesOpened += 1
        } catch {
          refused += 1
          #expect(initiator.end == nil, "trial \(trial): ended by \(error)")
        }
      }
      #expect(responsesOpened == 1, "trial \(trial): response \(exchange) opened \(responsesOpened) times")
      delivered += requestsOpened + responsesOpened
      history += [frame, answer]
    }
    #expect(initiator.end == nil)
    #expect(responder.end == nil)
  }
  #expect(delivered == 60 * 8 * 2)
  #expect(refused > 100, "refused \(refused)")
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

import CerebryteCore
import Testing

@Test(.timeLimit(.minutes(1))) func anEventWindowLetsOneOfAKindThroughPerWindow() {
  var window = EventWindow(seconds: 60)
  let admitted = [
    window.admit("refused", at: 1_000), window.admit("refused", at: 1_059), window.admit("other", at: 1_059),
    window.admit("refused", at: 1_060),
  ]
  #expect(admitted == [0, nil, 0, 1])
}

/// A window let through at a time a clock that ran ahead read, and that a reset took back, is over: otherwise its
/// kind would be suppressed until true time reached it.
@Test(.timeLimit(.minutes(1))) func anEventWindowBegunAheadOfTheClockIsOver() {
  var window = EventWindow(seconds: 60)
  let admitted = [
    window.admit("refused", at: 10_000), window.admit("refused", at: 8_200),
    window.admit("refused", at: 8_201),
  ]
  #expect(admitted == [0, 0, nil])
}

/// A window with a capacity keeps that many kinds at most: a new kind ends the one let through longest ago, which
/// loses only its count of those suppressed, and the kind settles a tie.
@Test(.timeLimit(.minutes(1))) func anEventWindowWithACapacityEndsTheKindLetThroughLongestAgo() {
  var window = EventWindow(seconds: 60, capacity: 2)
  let admitted = [
    window.admit("a", at: 1_000), window.admit("b", at: 1_000), window.admit("a", at: 1_001),
    window.admit("c", at: 1_002), window.admit("a", at: 1_003), window.admit("c", at: 1_004),
    window.admit("b", at: 1_005),
  ]
  #expect(admitted == [0, 0, nil, 0, 0, nil, 0])
}

/// At the capacity, a kind already kept whose window is over makes no room: it ends no other kind, even one let
/// through before it, as when a reset took the clock back past its window.
@Test(.timeLimit(.minutes(1))) func aKeptKindAtTheCapacityEndsNoOtherKind() {
  var window = EventWindow(seconds: 60, capacity: 2)
  let admitted = [
    window.admit("b", at: 1_000), window.admit("a", at: 2_000), window.admit("a", at: 1_010),
    window.admit("b", at: 1_011),
  ]
  #expect(admitted == [0, 0, 0, nil])
}

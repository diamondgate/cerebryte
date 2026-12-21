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

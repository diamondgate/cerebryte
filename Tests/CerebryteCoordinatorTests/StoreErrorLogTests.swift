import CerebryteTestSupport
import Logging
import Testing

@testable import CerebryteCoordinator
@testable import CerebryteQueue

/// The storage error behind a `store_unavailable` answer is logged as a warning with its SQLite kind and code, and
/// nothing of the request.
@Test(.timeLimit(.minutes(1))) func aStoreErrorIsLoggedWithItsKindAndCode() {
  let log = CapturedLog()
  CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })(
    .storeError(kind: "full", code: 13, message: "database or disk is full", suppressed: 7))
  #expect(log.all.map(\.1) == ["store_error"])
  #expect(log.all.first?.0 == .warning)
  #expect(
    log.all.first?.2 == [
      "kind": "full", "code": "13", "message": "database or disk is full", "suppressed": "7",
    ])
}

@Test(.timeLimit(.minutes(1))) func aStoreErrorWithoutACodeLogsNone() {
  let log = CapturedLog()
  CoordinatorServer.noticeLogger(Logger(label: "test") { _ in log })(
    .storeError(kind: "other", code: nil, message: "odd", suppressed: 0))
  #expect(log.all.first?.2 == ["kind": "other", "message": "odd", "suppressed": "0"])
}

import ArgumentParser
import CerebryteQueue
import Testing

@testable import cerebryte_coordinator

private let stateDir = ["--state-dir", "/private/tmp/coordinator"]

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheEnrollmentAlertWindowIsTheDefault() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.enrollmentAlertWindowSeconds == JobQueue.defaultEnrollmentLogWindow)
  #expect(serve.enrollmentAlertWindowSeconds == 900)
}

/// Each end of the range is allowed, and a value between.
@Test(.timeLimit(.minutes(1)), arguments: [60, 120, 86_400] as [Int64])
func anEnrollmentAlertWindowInRangeIsTaken(seconds: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--enrollment-alert-window-seconds", "\(seconds)"])
  #expect(serve.enrollmentAlertWindowSeconds == seconds)
}

@Test(.timeLimit(.minutes(1))) func theEnrollmentAlertWindowIsInTheHelp() {
  #expect(Serve.helpMessage(columns: 400).contains("--enrollment-alert-window-seconds"))
}

/// A window outside its range refuses the command before anything is opened, naming the setting and its
/// range.
@Test(.timeLimit(.minutes(1)), arguments: [0, 59, 86_401, -1] as [Int64])
func anEnrollmentAlertWindowOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--enrollment-alert-window-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error)
      == "enrollment_alert_window_seconds is \(seconds); it must be from 60 to 86400"
  }
}

@Test(.timeLimit(.minutes(1))) func withoutTheOptionTheNodeWithoutPrekeyWaitIsTheDefault() throws {
  let serve = try Serve.parse(stateDir)
  #expect(serve.nodeWithoutPrekeyAfterSeconds == JobQueue.defaultNodeWithoutPrekeyAfter)
  #expect(serve.nodeWithoutPrekeyAfterSeconds == 30)
}

/// Each end of the range is allowed, and a value between.
@Test(.timeLimit(.minutes(1)), arguments: [30, 60, 3_600] as [Int64])
func aNodeWithoutPrekeyWaitInRangeIsTaken(seconds: Int64) throws {
  let serve = try Serve.parse(stateDir + ["--node-without-prekey-after-seconds", "\(seconds)"])
  #expect(serve.nodeWithoutPrekeyAfterSeconds == seconds)
}

@Test(.timeLimit(.minutes(1))) func theNodeWithoutPrekeyWaitIsInTheHelp() {
  #expect(Serve.helpMessage(columns: 400).contains("--node-without-prekey-after-seconds"))
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 29, 3_601, -1] as [Int64])
func aNodeWithoutPrekeyWaitOutOfRangeIsRefused(seconds: Int64) {
  #expect {
    try Serve.parse(stateDir + ["--node-without-prekey-after-seconds=\(seconds)"])
  } throws: { error in
    Serve.message(for: error)
      == "node_without_prekey_after_seconds is \(seconds); it must be from 30 to 3600"
  }
}

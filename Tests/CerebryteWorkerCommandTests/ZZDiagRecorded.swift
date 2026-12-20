// TEMPORARY DIAGNOSTIC (branch diag/open-lock-timing): never merged. See OpenLockDiagnostics.swift.
import CerebryteStorage
import Testing

struct DiagRecorded: TestTrait, TestScoping {
  func provideScope(
    for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
  ) async throws {
    let bundle = String(test.sourceLocation.fileID.split(separator: "/").first ?? "unknown")
    if test.isParameterized && testCase == nil {
      try await function()
      return
    }
    OpenLockDiagnostics.testBegan(bundle: bundle)
    defer { OpenLockDiagnostics.testEnded(bundle: bundle) }
    try await function()
  }
}

extension Trait where Self == DiagRecorded {
  static var diagRecorded: Self { Self() }
}

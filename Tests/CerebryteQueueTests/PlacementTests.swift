import CerebryteJobs
import Foundation
import Testing

@testable import CerebryteQueue

private func job(
  _ byte: UInt8, band: Band = .batch, submittedAt: Int64 = 100, submitter: String = "laptop",
  labels: [String] = [], memory: Int64 = 1, gpus: Int64 = 0, vmSlots: Int64 = 0
) -> JobRow {
  JobRow(
    id: Data(repeating: byte, count: 32), submitter: submitter, uniqueID: Data(repeating: byte, count: 16),
    spec: Data(),
    schedule: ValidSchedule(
      jobClass: "build", band: band, nodeLabels: labels,
      resources: Resources(memoryBytes: memory, cpuMillis: 0, gpus: gpus, macosVMSlots: vmSlots),
      retrySafety: .idempotent, maxRuntimeSeconds: 60),
    issuedAt: 0, expiresAt: 1000, submittedAt: submittedAt, notBefore: 0, state: .queued,
    stateReason: .submitted,
    infrastructureRetries: 0, cancelObject: nil, rosterVersion: 1)
}

/// Every job these tests make is sealed to the node.
private let sealedToNode = Set((1...6).map { Data(repeating: UInt8($0), count: 32) })

private let roomy = PlacementNode(
  labels: ["apple-silicon", "macos"],
  free: Resources(memoryBytes: 100, cpuMillis: 0, gpus: 1, macosVMSlots: 2),
  excluded: [], sealedTo: sealedToNode)
private let unlimited = PlacementLimits(liveAttempts: [:], limited: [], liveAttemptLimit: 2)

@Test(.timeLimit(.minutes(1)), .diagRecorded) func higherBandsGoFirstThenOlderSubmissionsThenLowerJobIDs() {
  let jobs = [
    job(1, band: .background, submittedAt: 1), job(2, band: .batch, submittedAt: 5),
    job(3, band: .ci, submittedAt: 9),
    job(4, band: .ci, submittedAt: 7), job(5, band: .interactive, submittedAt: 20),
    job(6, band: .interactive, submittedAt: 20),
  ]
  var remaining = jobs
  var order: [UInt8] = []
  while let next = place(remaining, on: roomy, limits: unlimited) {
    order.append(next.id[0])
    remaining.removeAll { $0.id == next.id }
  }
  #expect(order == [5, 6, 4, 3, 2, 1])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func labelsMustAllBeOnTheNode() {
  #expect(place([job(1, labels: ["macos"])], on: roomy, limits: unlimited) != nil)
  #expect(place([job(1, labels: ["macos", "apple-silicon"])], on: roomy, limits: unlimited) != nil)
  #expect(place([job(1, labels: ["linux"])], on: roomy, limits: unlimited) == nil)
  #expect(place([job(1, labels: ["macos", "gpu"])], on: roomy, limits: unlimited) == nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func memoryGPUsAndVMSlotsMustFit() {
  #expect(place([job(1, memory: 100)], on: roomy, limits: unlimited) != nil)
  #expect(place([job(1, memory: 101)], on: roomy, limits: unlimited) == nil)
  #expect(place([job(1, gpus: 1)], on: roomy, limits: unlimited) != nil)
  #expect(place([job(1, vmSlots: 2)], on: roomy, limits: unlimited) != nil)
  let busy = PlacementNode(
    labels: roomy.labels, free: Resources(memoryBytes: 100, cpuMillis: 0, gpus: 0, macosVMSlots: 1),
    excluded: [], sealedTo: sealedToNode)
  #expect(place([job(1, gpus: 1)], on: busy, limits: unlimited) == nil)
  #expect(place([job(1, vmSlots: 2)], on: busy, limits: unlimited) == nil)
  // A job that does not fit does not block a smaller one behind it.
  #expect(
    place([job(1, band: .interactive, memory: 500), job(2, memory: 5)], on: roomy, limits: unlimited)?.id[0]
      == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func limitedSubmittersRunAtMostTheirLiveAttemptLimit() {
  let limits = PlacementLimits(
    liveAttempts: ["agent-1": 2, "agent-2": 1], limited: ["agent-1", "agent-2"], liveAttemptLimit: 2)
  #expect(place([job(1, submitter: "agent-1")], on: roomy, limits: limits) == nil)
  #expect(place([job(1, submitter: "agent-2")], on: roomy, limits: limits) != nil)
  // Unlimited submitters are not held back by their count.
  let operatorLimits = PlacementLimits(liveAttempts: ["laptop": 50], limited: [], liveAttemptLimit: 2)
  #expect(place([job(1)], on: roomy, limits: operatorLimits) != nil)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeThatRefusedAJobIsNotOfferedItAgain() {
  let refusing = PlacementNode(
    labels: roomy.labels, free: roomy.free, excluded: [Data(repeating: 1, count: 32)], sealedTo: sealedToNode)
  #expect(place([job(1)], on: refusing, limits: unlimited) == nil)
  #expect(place([job(1), job(2)], on: refusing, limits: unlimited)?.id[0] == 2)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func aNodeIsOfferedOnlyJobsSealedToIt() {
  let node = PlacementNode(
    labels: roomy.labels, free: roomy.free, excluded: [], sealedTo: [Data(repeating: 2, count: 32)])
  #expect(place([job(1)], on: node, limits: unlimited) == nil)
  #expect(place([job(1, band: .interactive), job(2)], on: node, limits: unlimited)?.id[0] == 2)
}

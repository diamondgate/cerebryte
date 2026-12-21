import CerebryteMetrics
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import CerebryteWorker

/// The host's memory as a test sets it: pressure events it sends, and the swap in use. Counts how often the
/// worker asked for the next event, so a test knows when one was dealt with.
final class FakeMemoryWatch: MemoryWatch {
  private struct Events {
    var pending: [MemoryPressureLevel] = []
    var waiting: CheckedContinuation<MemoryPressureLevel?, Never>?
    var requests = 0
  }

  private let events = Mutex(Events())
  private let swap = Mutex<Int64?>(0)

  func pressureEvents() -> AsyncStream<MemoryPressureLevel> {
    AsyncStream { await self.next() }
  }

  /// The next event, or nil once the consumer is cancelled.
  private func next() async -> MemoryPressureLevel? {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ready = events.withLock { events -> MemoryPressureLevel?? in
          events.requests += 1
          if Task.isCancelled { return .some(nil) }
          guard !events.pending.isEmpty else {
            events.waiting = continuation
            return nil
          }
          return events.pending.removeFirst()
        }
        if let ready { continuation.resume(returning: ready) }
      }
    } onCancel: {
      events.withLock { events in
        defer { events.waiting = nil }
        return events.waiting
      }?.resume(returning: nil)
    }
  }

  /// Times the worker asked for an event: one more than the events it has dealt with, once it waits again.
  var requests: Int { events.withLock { $0.requests } }

  func swapUsedBytes() -> Int64? { swap.withLock { $0 } }

  func signal(_ level: MemoryPressureLevel) {
    let waiting = events.withLock { events in
      guard let waiting = events.waiting else {
        events.pending.append(level)
        return nil as CheckedContinuation<MemoryPressureLevel?, Never>?
      }
      events.waiting = nil
      return waiting
    }
    waiting?.resume(returning: level)
  }

  func setSwap(_ bytes: Int64?) { swap.withLock { $0 = bytes } }
}

/// Memory pressure is logged and counted while an attempt runs, and only then: the reserve is what keeps the
/// host's own work out of the jobs' way.
@Test(.timeLimit(.minutes(1))) func memoryPressureIsLoggedWhileAnAttemptRuns() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  let watching = Task { await engine.watchMemoryPressure() }
  defer { watching.cancel() }
  setup.memory.signal(.critical)
  try await eventually { setup.memory.requests == 2 }
  #expect(setup.log.entries("memory_pressure").isEmpty)
  try await setup.started(try setup.fleet.offer(try setup.fleet.diagnosticSpec()), on: engine)
  try await eventually { await engine.isRunningAttempts }
  setup.memory.signal(.warning)
  try await eventually { setup.memory.requests == 3 }
  let logged = setup.log.entries("memory_pressure")
  #expect(logged.map(\.level) == [.warning])
  #expect(logged.map { $0.metadata["level"] } == ["warning"])
  #expect(
    engine.metrics.series(MetricCatalogue.workerMemoryPressureEventsTotal) == [["level": "warning"]: 1])
}

/// Swap in use is read with each heartbeat and logged while an attempt runs and swap is in use.
@Test(.timeLimit(.minutes(1))) func swapInUseIsLoggedWithHeartbeatsWhileAnAttemptRuns() async throws {
  let setup = try EngineSetup()
  let engine = try await setup.readyEngine()
  setup.memory.setSwap(3 << 30)
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  #expect(setup.log.entries("swap_in_use").isEmpty)
  #expect(engine.metrics.value(MetricCatalogue.workerSwapUsedBytes) == nil)

  try await setup.started(try setup.fleet.offer(try setup.fleet.diagnosticSpec()), on: engine)
  try await eventually { await engine.isRunningAttempts }
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  setup.memory.setSwap(0)
  try await setup.heartbeatRound(engine, reply: try setup.reply())
  let logged = setup.log.entries("swap_in_use")
  #expect(logged.map(\.level) == [.info])
  #expect(logged.map { $0.metadata["bytes"] } == ["\(3 << 30)"])
  #expect(engine.metrics.value(MetricCatalogue.workerSwapUsedBytes) == 0)
}

/// The host's own detector and swap reading give sane values on the build Mac; no exact numbers.
@Test(.timeLimit(.minutes(1))) func theSystemDetectorsReadThisHost() throws {
  let detector = SystemCapacityDetector()
  #expect(detector.physicalMemoryBytes >= 1 << 30)
  #expect(detector.processorCount >= 1)
  let capacity = try NodeCapacity.allocatable(detectedBy: detector, systemReserveBytes: nil)
  #expect(capacity.memoryBytes > 0)
  #expect(capacity.memoryBytes < detector.physicalMemoryBytes)
  #expect(capacity.cpuMillis == detector.processorCount * 1000)
  #expect(capacity.gpus == (detector.hasGPU ? 1 : 0))
  #expect(capacity.macosVMSlots == 0)
  let swap = try #require(SystemMemoryWatch().swapUsedBytes())
  #expect(swap >= 0)
}

/// Watching memory pressure stops when the watch is no longer wanted.
@Test(.timeLimit(.minutes(1))) func theSystemPressureWatchEndsWhenCancelled() async throws {
  let watching = Task {
    for await _ in SystemMemoryWatch().pressureEvents() {}
  }
  watching.cancel()
  try await value(of: Task { await watching.value })
}

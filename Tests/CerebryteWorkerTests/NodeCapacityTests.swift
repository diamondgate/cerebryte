import CerebryteJobs
import Testing

@testable import CerebryteWorker

private let gib: Int64 = 1 << 30

/// The banded part of the reserve, at and either side of each band boundary: 25% of the first 4 GiB, 20% of the
/// next 4, 10% of the next 8, 6% from 16 to 128 GiB and 2% above, each band rounded down to whole bytes.
private let bandBoundaries: [(Int64, Int64)] = [
  (4 * gib - 4, 1_073_741_823), (4 * gib, 1_073_741_824), (4 * gib + 5, 1_073_741_825),
  (8 * gib, 1_932_735_283), (8 * gib + 10, 1_932_735_284),
  (16 * gib, 2_791_728_742), (16 * gib + 50, 2_791_728_745),
  (128 * gib, 10_007_273_799), (128 * gib + 100, 10_007_273_801),
]

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: bandBoundaries)
func theBandsMeetAtTheirBoundaries(physical: Int64, banded: Int64) {
  #expect(SystemReserve.banded(physicalMemoryBytes: physical) == banded)
}

/// Never less than 4 GiB, which covers every node up to about 39 GiB.
private let examples: [(Int64, Int64)] = [
  (16 * gib, 4_294_967_296), (32 * gib, 4_294_967_296), (40 * gib, 4_337_916_968),
  (64 * gib, 5_884_105_195), (128 * gib, 10_007_273_799), (512 * gib, 18_253_611_007),
]

@Test(.timeLimit(.minutes(1)), .diagRecorded, arguments: examples)
func theReserveIsTheBandsWithAFloor(physical: Int64, reserve: Int64) {
  #expect(SystemReserve.bytes(physicalMemoryBytes: physical) == reserve)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func allocatableCapacityIsWhatIsDetectedLessTheReserve() throws {
  let detector = FixedCapacityDetector(physicalMemoryBytes: 64 * gib, processorCount: 12, hasGPU: true)
  #expect(
    try NodeCapacity.allocatable(detectedBy: detector, systemReserveBytes: nil)
      == Capacity(memoryBytes: 64 * gib - 5_884_105_195, cpuMillis: 12_000, gpus: 1, macosVMSlots: 0))
  let noGPU = FixedCapacityDetector(physicalMemoryBytes: 64 * gib, processorCount: 4, hasGPU: false)
  #expect(
    try NodeCapacity.allocatable(detectedBy: noGPU, systemReserveBytes: 60 * gib)
      == Capacity(memoryBytes: 4 * gib, cpuMillis: 4_000, gpus: 0, macosVMSlots: 0))
}

/// A reserve that leaves nothing for jobs stops the worker from starting, rather than reporting no memory.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aReserveOfAllTheMemoryIsRefused() {
  let small = FixedCapacityDetector(physicalMemoryBytes: 4 * gib, processorCount: 4, hasGPU: false)
  #expect(throws: NodeCapacityError.reserveNotBelowPhysicalMemory(reserve: 4 * gib, physical: 4 * gib)) {
    try NodeCapacity.allocatable(detectedBy: small, systemReserveBytes: nil)
  }
  let large = FixedCapacityDetector(physicalMemoryBytes: 64 * gib, processorCount: 4, hasGPU: false)
  #expect(throws: NodeCapacityError.reserveNotBelowPhysicalMemory(reserve: 64 * gib, physical: 64 * gib)) {
    try NodeCapacity.allocatable(detectedBy: large, systemReserveBytes: 64 * gib)
  }
  #expect(throws: NodeCapacityError.negativeReserve) {
    try NodeCapacity.allocatable(detectedBy: large, systemReserveBytes: -1)
  }
  #expect(throws: Never.self) { try NodeCapacity.allocatable(detectedBy: large, systemReserveBytes: 0) }
}

struct FixedCapacityDetector: CapacityDetector {
  let physicalMemoryBytes: Int64
  let processorCount: Int64
  let hasGPU: Bool
}

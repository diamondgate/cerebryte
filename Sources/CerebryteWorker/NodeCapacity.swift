import CerebryteJobs

/// What the node has, as detected once at start-up. The real detector reads the host; tests inject values.
public protocol CapacityDetector: Sendable {
  var physicalMemoryBytes: Int64 { get }
  var processorCount: Int64 { get }
  var hasGPU: Bool { get }
}

/// The memory kept back for the operating system and everything else on the node, until console-set reserves
/// replace it. `--system-reserve-bytes` overrides it.
public enum SystemReserve {
  public static let floorBytes: Int64 = 4 << 30

  private static let gib: Int64 = 1 << 30
  /// Each band's upper bound and the percentage of the memory within it that is reserved.
  private static let bands: [(upTo: Int64, percent: Int64)] = [
    (4 * gib, 25), (8 * gib, 20), (16 * gib, 10), (128 * gib, 6), (.max, 2),
  ]

  public static func bytes(physicalMemoryBytes: Int64) -> Int64 {
    max(floorBytes, banded(physicalMemoryBytes: physicalMemoryBytes))
  }

  /// The banded part alone, each band rounded down to whole bytes.
  static func banded(physicalMemoryBytes physical: Int64) -> Int64 {
    var reserve: Int64 = 0
    var lower: Int64 = 0
    for band in bands where physical > lower {
      let inBand = min(physical, band.upTo) - lower
      // Exactly inBand × percent / 100 rounded down, without overflow for any band size.
      reserve += inBand / 100 * band.percent + inBand % 100 * band.percent / 100
      lower = band.upTo
    }
    return reserve
  }
}

/// The capacity a worker reports: stable and allocatable, what it gives to jobs rather than what is free now.
public enum NodeCapacity {
  public static func allocatable(
    detectedBy detector: some CapacityDetector, systemReserveBytes override: Int64?
  ) throws(NodeCapacityError) -> Capacity {
    let physical = detector.physicalMemoryBytes
    let reserve = override ?? SystemReserve.bytes(physicalMemoryBytes: physical)
    guard reserve >= 0 else { throw .negativeReserve }
    guard reserve < physical else {
      throw .reserveNotBelowPhysicalMemory(reserve: reserve, physical: physical)
    }
    // VM slots stay 0 until a VM executor exists: nothing could use them.
    return Capacity(
      memoryBytes: physical - reserve, cpuMillis: detector.processorCount * 1000,
      gpus: detector.hasGPU ? 1 : 0,
      macosVMSlots: 0)
  }
}

public enum NodeCapacityError: Error, Equatable, Sendable {
  case negativeReserve
  /// The reserve leaves no memory for jobs; the worker does not start.
  case reserveNotBelowPhysicalMemory(reserve: Int64, physical: Int64)
}

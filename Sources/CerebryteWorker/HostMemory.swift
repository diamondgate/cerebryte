import Darwin
import Dispatch
import Foundation
import Metal

/// The host's capacity as the operating system reports it.
public struct SystemCapacityDetector: CapacityDetector {
  public init() {}

  public var physicalMemoryBytes: Int64 { Int64(clamping: ProcessInfo.processInfo.physicalMemory) }
  public var processorCount: Int64 { Int64(ProcessInfo.processInfo.activeProcessorCount) }
  public var hasGPU: Bool { MTLCreateSystemDefaultDevice() != nil }
}

/// A memory-pressure level the host signals.
public enum MemoryPressureLevel: String, Sendable {
  case warning, critical
}

/// What the worker watches of the host's memory while its attempts run, to tell whether its system reserve is
/// enough. The real watch reads the host; tests inject values.
public protocol MemoryWatch: Sendable {
  /// Each memory-pressure event the host signals, until the stream's consumer stops.
  func pressureEvents() -> AsyncStream<MemoryPressureLevel>
  /// The swap in use now, in bytes; nil when it cannot be read.
  func swapUsedBytes() -> Int64?
}

/// The host's memory-pressure events, from a dispatch source, and its swap use, from `vm.swapusage`.
public struct SystemMemoryWatch: MemoryWatch {
  public init() {}

  public func pressureEvents() -> AsyncStream<MemoryPressureLevel> {
    AsyncStream { continuation in
      let source = PressureSource()
      source.start { continuation.yield($0) }
      continuation.onTermination = { _ in source.stop() }
    }
  }

  public func swapUsedBytes() -> Int64? {
    var usage = xsw_usage()
    var size = MemoryLayout<xsw_usage>.size
    guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
    return Int64(clamping: usage.xsu_used)
  }
}

/// A dispatch memory-pressure source, started once and cancelled once.
private final class PressureSource: Sendable {
  private let source = DispatchSource.makeMemoryPressureSource(
    eventMask: [.warning, .critical], queue: DispatchQueue(label: "cerebryte-worker.memory-pressure"))

  func start(_ signal: @escaping @Sendable (MemoryPressureLevel) -> Void) {
    source.setEventHandler { [source] in
      let event = source.data
      if event.contains(.critical) {
        signal(.critical)
      } else if event.contains(.warning) {
        signal(.warning)
      }
    }
    source.activate()
  }

  func stop() { source.cancel() }
}

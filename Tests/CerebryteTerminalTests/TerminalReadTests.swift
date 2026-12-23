import Foundation
import Synchronization
import Testing

@testable import CerebryteTerminal

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// A read is stamped as the device reads it, not when the stream's reader takes it: a reader that is slow to take
/// it cannot make keys typed early look typed late.
@Test(.timeLimit(.minutes(1))) func aReadIsStampedWhenTheDeviceReadsIt() async throws {
  var ends: [Int32] = [0, 0]
  try #require(pipe(&ends) == 0)
  defer { close(ends[0]) }
  let clock = Mutex((now: Duration.seconds(1), asked: 0))
  let reads = StandardTerminalDevice.reads(from: ends[0]) {
    clock.withLock { clock in
      clock.asked += 1
      return clock.now
    }
  }

  #expect(write(ends[1], "y", 1) == 1)
  var stamped = false
  for _ in 0..<4000 where !stamped {
    stamped = clock.withLock { $0.asked > 0 }
    if !stamped { try await Task.sleep(for: .milliseconds(5)) }
  }
  try #require(stamped)
  clock.withLock { $0.now = .seconds(5) }

  var taken = reads.makeAsyncIterator()
  #expect(await taken.next() == TerminalRead(bytes: Array("y".utf8), time: .seconds(1)))
  close(ends[1])
  #expect(await taken.next() == nil)
}

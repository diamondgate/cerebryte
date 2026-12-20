import CerebryteStorage
import Foundation
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func recentContentHashesForgetTheOldestBeyondTheirCapacity() {
  var recent = RecentContentHashes(capacity: 2)
  let inserted = [1, 2, 1, 3, 2, 1].map { recent.insert(Data([UInt8($0)])) }
  #expect(inserted == [true, true, false, true, false, true])
}

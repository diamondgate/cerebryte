import CerebryteProtocol
import Foundation
import Testing

private let id = SignedObjectHeader.newUniqueID()
private let key = ReplayKey(signer: .rosterKey("alice"), uniqueID: id)

private func at(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }

@Test(.timeLimit(.minutes(1)), .diagRecorded) func firstInsertSucceedsAndASecondIsRefused() throws {
  let store = InMemoryReplayStore()
  #expect(!store.contains(key, at: at(0)))
  #expect(store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(store.contains(key, at: at(1)))
  #expect(!store.insert(key, retainUntil: at(100), at: at(1)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func entriesAreRetainedThroughTheirRetentionTimeAndDroppedAfter() throws {
  let store = InMemoryReplayStore()
  #expect(store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(store.contains(key, at: at(100)))
  #expect(!store.insert(key, retainUntil: at(200), at: at(100)))
  #expect(!store.contains(key, at: at(101)))
  #expect(store.insert(key, retainUntil: at(200), at: at(101)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theSameUniqueIDFromAnotherSignerIsADifferentKey() throws {
  let store = InMemoryReplayStore()
  #expect(store.insert(key, retainUntil: at(100), at: at(0)))
  #expect(store.insert(ReplayKey(signer: .rosterKey("bob"), uniqueID: id), retainUntil: at(100), at: at(0)))
  #expect(store.insert(ReplayKey(signer: .developmentKey, uniqueID: id), retainUntil: at(100), at: at(0)))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func expiredEntriesArePrunedOnInsert() throws {
  let store = InMemoryReplayStore()
  for _ in 0..<10 {
    let other = ReplayKey(signer: .rosterKey("alice"), uniqueID: SignedObjectHeader.newUniqueID())
    #expect(store.insert(other, retainUntil: at(10), at: at(0)))
  }
  #expect(store.count == 10)
  // Lapsed more than the clock tolerance ago.
  #expect(store.insert(key, retainUntil: at(200), at: at(10 + SignedObjectVerifier.clockTolerance + 1)))
  #expect(store.count == 1)
}

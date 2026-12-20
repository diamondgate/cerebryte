import CerebryteJobs
import CerebryteProtocol
import CerebryteTestSupport
import Foundation
import Testing

// A submitter checks every prekey a directory reply carries against its own roster before it seals to any
// (docs/spec/sealed-box.md, "Prekeys"). The coordinator adds no authority, so the reply is bounded first.

@Test(.timeLimit(.minutes(1)), .diagRecorded) func directoryPrekeysAreCheckedAgainstTheSubmittersRoster() throws {
  let fleet = try Fleet()
  let mac = try fleet.publishedPrekey(for: Fleet.mac)
  let linux = try fleet.publishedPrekey(for: Fleet.linux)
  let byLaptop = try fleet.prekey(for: Fleet.laptop, key: try Fleet.prekeyKey(for: Fleet.mac))
  let expired = try fleet.publishedPrekey(for: Fleet.otherMac, issuedAt: Fleet.start - 7200, lifetime: 3600)
  let read = DirectoryPrekeys(
    [mac, byLaptop, Data("junk".utf8), linux, expired], under: fleet.roster, highestEpochSeen: 1,
    clock: fleet.clock)
  #expect(read.prekeys.map(\.node) == [Fleet.mac, Fleet.linux])
  #expect(read.prekeys.map(\.encoded) == [mac, linux])
  #expect(
    read.refused == [
      .init(node: nil, reason: "signers_not_authorized"), .init(node: nil, reason: "malformed"),
      .init(node: Fleet.otherMac, reason: "expired"),
    ])
  // A prekey is read many times: the same reply read again is accepted again.
  let again = DirectoryPrekeys([mac], under: fleet.roster, highestEpochSeen: 1, clock: fleet.clock)
  #expect(again.prekeys.map(\.encoded) == [mac])
}

/// Each prekey is at most 64 KiB; copies by content or unique id are dropped; at most two per node are checked.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aDirectoryReplyIsBoundedBeforeAnySignatureIsChecked() throws {
  let fleet = try Fleet()
  let uniqueID = SignedObjectHeader.newUniqueID()
  let first = try fleet.publishedPrekey(for: Fleet.mac, uniqueID: uniqueID)
  // Signed again under the same unique id: other bytes, the same prekey id.
  let sameID = try fleet.publishedPrekey(for: Fleet.mac, uniqueID: uniqueID)
  #expect(first != sameID)
  let second = try fleet.publishedPrekey(for: Fleet.mac, issuedAt: Fleet.start + 1)
  let third = try fleet.publishedPrekey(for: Fleet.mac, issuedAt: Fleet.start + 2)
  let oversized = Data(count: DirectoryPrekeys.maximumPrekeyBytes + 1)
  let read = DirectoryPrekeys(
    [first, first, sameID, oversized, second, third], under: fleet.roster, highestEpochSeen: 1,
    clock: fleet.clock)
  #expect(read.prekeys.map(\.encoded) == [first, second])
  #expect(
    read.refused == [
      .init(node: nil, reason: "prekey_too_large"), .init(node: Fleet.mac, reason: "too_many_prekeys"),
    ])
  #expect(DirectoryPrekeys.maximumPrekeyBytes == 65_536)
}

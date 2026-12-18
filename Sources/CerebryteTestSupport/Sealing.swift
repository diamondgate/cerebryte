import CerebryteJobs
import CerebryteProtocol
import Foundation
import Synchronization

extension Fleet {
  /// The private prekey of `node`, generated once per process and shared by every fleet: like the fleet's shared
  /// signing keys, most tests need only a key the node's worker and the test agree on.
  public static func prekeyKey(for node: String) throws -> PrekeyPrivateKey {
    try prekeyKeys.withLock { keys throws(PrekeyKeyError) in
      if let key = keys[node] { return key }
      let key = try PrekeyPrivateKey()
      keys[node] = key
      return key
    }
  }

  private static let prekeyKeys = Mutex<[String: PrekeyPrivateKey]>([:])

  /// `node`'s signed prekey for its shared private key, issued at the fleet's start and valid for the longest
  /// lifetime a prekey may have.
  public func publishedPrekey(
    for node: String = Fleet.mac, issuedAt: Int64 = Fleet.start,
    lifetime: Int64 = PrekeyVerifier.maximumLifetime,
    epoch: UInt64 = 1, rosterVersion: UInt64 = 1, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try prekey(
      for: node, key: try Self.prekeyKey(for: node), issuedAt: issuedAt, lifetime: lifetime, epoch: epoch,
      rosterVersion: rosterVersion, uniqueID: uniqueID)
  }

  /// The fleet's nodes, the vault node among them: every one is a recipient of a job spec unless a test says
  /// otherwise.
  public static let nodes = [Fleet.vault, Fleet.mac, Fleet.otherMac, Fleet.linux]

  /// `node`'s standing prekey: one per node and fleet, issued at the fleet's start for the longest lifetime a prekey
  /// may have, for the node's shared private key, and checked against the genesis roster then. Job specs are sealed
  /// to it, and a worker set up with it opens them.
  public func standingPrekey(for node: String) throws -> VerifiedPrekey {
    let key = StandingPrekey(roster: roster.contentHash, node: node)
    return try Self.standingPrekeys.withLock { prekeys in
      if let prekey = prekeys[key] { return prekey }
      let prekey = try PrekeyVerifier(roster: roster, highestEpochSeen: 1, clock: ManualClock(Self.start))
        .check(
          try publishedPrekey(for: node))
      prekeys[key] = prekey
      return prekey
    }
  }

  /// The private prekey `node` holds for `prekeyID`, as a worker with every standing prekey of the node would: nil
  /// for any other id.
  public static func standingKey(_ prekeyID: UUID, of node: String) -> PrekeyPrivateKey? {
    let standing = standingPrekeys.withLock { prekeys in
      prekeys.contains { $0.key.node == node && $0.value.prekeyID == prekeyID }
    }
    return standing ? try? prekeyKey(for: node) : nil
  }

  private struct StandingPrekey: Hashable {
    /// The genesis roster's content hash names the fleet's keys and trust.
    let roster: Data
    let node: String
  }

  private static let standingPrekeys = Mutex<[StandingPrekey: VerifiedPrekey]>([:])

  /// `payload` sealed for a job spec that `signer` signs under `uniqueID` in `fleetID`, to the standing prekeys of
  /// `nodes`.
  public func sealed(
    _ payload: Data, to nodes: [String], by signer: String, uniqueID: UUID, fleetID: UUID = Fleet.fleetID
  ) throws -> Data {
    try SealedBox.seal(
      payload, to: nodes.map { try standingPrekey(for: $0).recipient },
      binding: JobPayloadSeal.binding(fleetID: fleetID, signer: .rosterKey(signer), uniqueID: uniqueID))
  }

  /// A job spec whose payload is not sealed, which every submit and worker refuses.
  public func cleartextJobSpec(
    by signer: String = Fleet.laptop, schedule: Schedule = Fleet.defaultSchedule,
    payload: Data = Data("echo hello".utf8)
  ) throws -> Data {
    try sign(
      .jobSpec, body: encode(JobSpecBody(schedule: schedule, payload: payload)), by: signer, lifetime: 3600)
  }

  /// A signed `directory-request`, by the laptop unless told otherwise.
  public func directoryRequest(
    by signer: String = Fleet.laptop, issuedAt: Int64? = nil, lifetime: Int64 = 60, epoch: UInt64 = 1,
    rosterVersion: UInt64 = 1, uniqueID: UUID = SignedObjectHeader.newUniqueID()
  ) throws -> Data {
    try sign(
      .directoryRequest, body: encode(DirectoryRequestBody()), by: signer, issuedAt: issuedAt,
      lifetime: lifetime,
      uniqueID: uniqueID, epoch: epoch, rosterVersion: rosterVersion)
  }
}

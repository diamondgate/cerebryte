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

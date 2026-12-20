import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// `run` loads the id enrollment pinned and the key pinned with it; a directory with no id pinned is not enrolled.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func theWorkerLoadsThePinnedNodeAndItsKey() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(throws: NodeIdentityError.notEnrolled) {
    try NodeIdentity.load(stateDirectory: directory.path, database: database)
  }
  let pinned = try pinNode(in: directory.path, database: database)
  let loaded = try NodeIdentity.load(stateDirectory: directory.path, database: database)
  #expect(loaded.nodeID == Fleet.mac)
  #expect(loaded.publicKey.rawRepresentation == pinned.publicKey.rawRepresentation)
}

/// A key file swapped after enrollment, or removed, is never taken as the node's key.
@Test(.timeLimit(.minutes(1)), .diagRecorded) func aKeyFileThatIsNotThePinnedKeyIsRefused() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  try pinNode(in: directory.path, database: database)
  let path = NodeKeyFile.path(in: directory.path)
  try FileManager.default.removeItem(atPath: path)
  #expect(throws: NodeIdentityError.keyFile(.io(errno: ENOENT))) {
    try NodeIdentity.load(stateDirectory: directory.path, database: database)
  }
  _ = try NodeKeyFile.create(at: path)
  #expect(throws: NodeIdentityError.keyNotPinned) {
    try NodeIdentity.load(stateDirectory: directory.path, database: database)
  }
}

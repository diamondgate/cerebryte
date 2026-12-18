import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

@testable import CerebryteWorker

/// `init` creates the node's key in its state directory and pins its id with that key; `run` loads both.
@Test(.timeLimit(.minutes(1))) func initializingPinsTheNodeIDWithANewKey() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(throws: NodeIdentityError.notInitialized) {
    try NodeIdentity.load(stateDirectory: directory.path, database: database)
  }
  let created = try NodeIdentity.initialize(
    nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start)
  #expect(try directory.mode(of: NodeKeyFile.path(in: directory.path)) == 0o600)
  let loaded = try NodeIdentity.load(stateDirectory: directory.path, database: database)
  #expect(loaded.nodeID == Fleet.mac)
  #expect(loaded.publicKey.rawRepresentation == created.publicKey.rawRepresentation)
}

/// Running `init` again with the same id changes nothing, also after one that stopped between creating the key
/// and pinning the id; with another id it is refused.
@Test(.timeLimit(.minutes(1))) func initializingAgainKeepsThePinnedNode() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  let key = try NodeKeyFile.create(at: NodeKeyFile.path(in: directory.path))
  let first = try NodeIdentity.initialize(
    nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start)
  #expect(first.publicKey.rawRepresentation == key.publicKey.rawRepresentation)
  let again = try NodeIdentity.initialize(
    nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start + 5)
  #expect(again.publicKey.rawRepresentation == key.publicKey.rawRepresentation)
  #expect(throws: NodeIdentityError.pinnedToAnotherNode(Fleet.mac)) {
    try NodeIdentity.initialize(
      nodeID: Fleet.otherMac, stateDirectory: directory.path, database: database, at: Fleet.start)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["", "Mac 1", "mac-\u{E9}", String(repeating: "a", count: 300)])
func anInvalidNodeIDIsRefused(nodeID: String) throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  #expect(throws: NodeIdentityError.invalidNodeID) {
    try NodeIdentity.initialize(
      nodeID: nodeID, stateDirectory: directory.path, database: database, at: Fleet.start)
  }
  #expect(!FileManager.default.fileExists(atPath: NodeKeyFile.path(in: directory.path)))
}

/// A key file swapped after `init`, or removed, is never taken as the node's key.
@Test(.timeLimit(.minutes(1))) func aKeyFileThatIsNotThePinnedKeyIsRefused() throws {
  let directory = try TemporaryDirectory()
  let database = try StateDatabase.open(WorkerDatabase.kind, in: directory.path, at: Fleet.start)
  _ = try NodeIdentity.initialize(
    nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start)
  let path = NodeKeyFile.path(in: directory.path)
  try FileManager.default.removeItem(atPath: path)
  for attempt in [
    { try NodeIdentity.load(stateDirectory: directory.path, database: database) },
    {
      try NodeIdentity.initialize(
        nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start)
    },
  ] {
    #expect(throws: NodeIdentityError.keyFile(.io(errno: ENOENT))) { _ = try attempt() }
  }
  _ = try NodeKeyFile.create(at: path)
  #expect(throws: NodeIdentityError.keyNotPinned) {
    try NodeIdentity.load(stateDirectory: directory.path, database: database)
  }
  #expect(throws: NodeIdentityError.keyNotPinned) {
    try NodeIdentity.initialize(
      nodeID: Fleet.mac, stateDirectory: directory.path, database: database, at: Fleet.start)
  }
}

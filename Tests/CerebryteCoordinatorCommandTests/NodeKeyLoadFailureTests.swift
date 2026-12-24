import CerebryteDeviceEnrollment
import CerebryteProtocol
import CerebryteStorage
import CerebryteTestSupport
import Foundation
import Testing

// How a failure to load the node key `serve` answers sessions with is told apart: one that passes by itself, which
// the coordinator tries again, or one that says the key is wrong, which keeps it unusable.

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (.keyFile(.io(errno: EMFILE)), .transient(cause: "EMFILE")),
    (.keyFile(.io(errno: ENOENT)), .definite(cause: "ENOENT")),
    (.keyFile(.malformed), .definite(cause: "malformed")),
    (.keyFile(.insecurePermissions), .definite(cause: "insecure_permissions")),
    (.hardwareKeyStorage(.io(path: "/state/node-hardware-key", errno: ENFILE)), .transient(cause: "ENFILE")),
    (.hardwareKeyStorage(.io(path: "/state/node-hardware-key", errno: EACCES)), .definite(cause: "EACCES")),
    (
      .hardwareKeyStorage(.wrongOwner(path: "/state/node-hardware-key")),
      .definite(cause: "hardware_key_storage")
    ),
    (.hardwareKeyFile("malformed"), .definite(cause: "hardware_key_file")),
    (.keyNotPinned, .definite(cause: "key_not_pinned")),
    (.notEnrolled, .definite(cause: "not_enrolled")),
    (.storage("database"), .definite(cause: "storage")),
  ] as [(NodeIdentityError, KeyLoadFailure)])
func aNodeKeyFailureIsTransientOnlyForASystemCallThatMayPass(
  error: NodeIdentityError, failure: KeyLoadFailure
) {
  #expect(error.keyLoadFailure == failure)
}

/// The Secure Enclave key file's own read failures keep their errno, so one that passes is told apart. Nothing here
/// reaches the Secure Enclave: the file is not there.
@Test(.timeLimit(.minutes(1))) func aSecureEnclaveKeyFileThatCannotBeReadKeepsItsErrno() throws {
  let directory = try TemporaryDirectory()
  let path = "\(directory.path)/node-hardware-key"
  let error = #expect(throws: NodeIdentityError.self) { try HardwareNodeKey.load(at: path) }
  guard case .hardwareKeyStorage(.io(_, errno: ENOENT)) = error else {
    Issue.record("\(String(describing: error))")
    return
  }
  #expect(error?.keyLoadFailure == .definite(cause: "ENOENT"))
}

/// What `serve` loads its key with: a state directory with no key is a definite failure.
@Test(.timeLimit(.minutes(1))) func aStateDirectoryWithNoNodeKeyIsADefiniteFailure() throws {
  let directory = try TemporaryDirectory()
  let error = #expect(throws: NodeIdentityError.self) { try NodeKey.load(in: directory.path) }
  #expect(error?.keyLoadFailure == .definite(cause: "ENOENT"))
}

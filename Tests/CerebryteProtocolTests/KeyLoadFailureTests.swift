import CerebryteProtocol
import Foundation
import Testing

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

// Which failures to load a key pass by themselves, so a caller may load it again, and which say the key itself is
// wrong, so a caller keeps it unusable.

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (EMFILE, "EMFILE"), (ENFILE, "ENFILE"), (EINTR, "EINTR"), (EAGAIN, "EAGAIN"), (ENOMEM, "ENOMEM"),
    (EIO, "EIO"),
  ] as [(Int32, String)])
func aSystemCallThatMayPassIsTransient(code: Int32, name: String) {
  #expect(KeyLoadFailure(errno: code) == .transient(cause: name))
  #expect(SigningKeyFileError.io(errno: code).keyLoadFailure == .transient(cause: name))
}

/// Missing, refused permission and every errno not listed as passing are definite: they need an operator.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [(ENOENT, "ENOENT"), (EACCES, "EACCES"), (EPERM, "EPERM"), (ENOTDIR, "errno_\(ENOTDIR)")]
    as [(Int32, String)])
func aSystemCallThatNeedsAnOperatorIsDefinite(code: Int32, name: String) {
  #expect(KeyLoadFailure(errno: code) == .definite(cause: name))
  #expect(SigningKeyFileError.io(errno: code).keyLoadFailure == .definite(cause: name))
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (.insecurePermissions, "insecure_permissions"), (.wrongOwner, "wrong_owner"),
    (.notARegularFile, "not_a_regular_file"), (.malformed, "malformed"), (.alreadyExists, "already_exists"),
  ] as [(SigningKeyFileError, String)])
func aKeyFileRefusedForWhatItIsIsDefinite(error: SigningKeyFileError, cause: String) {
  #expect(error.keyLoadFailure == .definite(cause: cause))
  #expect(!error.keyLoadFailure.isTransient)
}

@Test(.timeLimit(.minutes(1))) func aFailureSaysWhetherItIsTransientAndItsCause() {
  #expect(KeyLoadFailure.transient(cause: "EMFILE").isTransient)
  #expect(!KeyLoadFailure.definite(cause: "malformed").isTransient)
  #expect(KeyLoadFailure.transient(cause: "EMFILE").cause == "EMFILE")
  #expect(KeyLoadFailure.definite(cause: "malformed").cause == "malformed")
}

@Test(.timeLimit(.minutes(1))) func aMissingNodeKeyFileIsDefinite() {
  let path = FileManager.default.temporaryDirectory
    .appendingPathComponent("cerebryte-test-\(UUID().uuidString)").appendingPathComponent(NodeKeyFile.name)
    .path
  let error = #expect(throws: SigningKeyFileError.self) { try NodeKeyFile.load(at: path) }
  #expect(error?.keyLoadFailure == .definite(cause: "ENOENT"))
}

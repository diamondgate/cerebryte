import CerebryteEnrollment
import CerebryteTestSupport
import Foundation
import Testing

// The enrollment pipes of docs/getting-started.md, typed into a shell as an operator types them: the built
// `cerebryte-dev`, `cerebryte-coordinator`, `cerebryte-worker` and `cerebryte`, each a real process. Each device's id
// comes from `cerebryte-dev enrollment random-id`, kept in a shell variable and given to both ends of the pipe. The
// keys are software keys, as on a Mac without a Secure Enclave. The worker's `enroll` measures its clock against
// 127.0.0.1 (`--time-server`), where no time server answers: its preflight only warns, at once, and no test reaches
// the network.

/// The id `random-id` drew, the request it was sent as and the 12 words the device showed, from its output.
struct ShownRequest {
  let id: String
  let requestID: String
  let lastSix: String

  /// Nil until `output` shows all three.
  init?(_ output: String) {
    let lines = output.split(separator: "\n").map(String.init)
    guard let id = lines.lazy.compactMap({ $0.wholeMatch(of: /id=(\S+)/) }).first,
      let request = lines.lazy.compactMap({ $0.wholeMatch(of: /Request ([0-9a-f-]{36}) is waiting .*/) })
        .first,
      let words = lines.lazy.compactMap({ $0.wholeMatch(of: /\ +([a-z]+(?: +[a-z]+){11})/) }).first
    else { return nil }
    self.id = String(id.output.1)
    requestID = String(request.output.1)
    lastSix = words.output.1.split(separator: " ").suffix(6).joined(separator: " ")
  }
}

/// A shell, with the package's executables first on its path and `variables` exported, running `script`. It is
/// launched as the leader of its own process group, and every process of its pipelines is in that group: a shell
/// released while it runs, as when a test fails, or not exited in time, is killed with its group, so that no
/// pipeline it started is left running.
final class Shell {
  let process: LaunchedExecutable

  init(_ script: String, _ variables: [String: String], outputIn directory: TemporaryDirectory) throws {
    let products = URL(fileURLWithPath: try LaunchedExecutable.path(of: "cerebryte-dev"))
      .deletingLastPathComponent()
    let exports = variables.merging(["PATH": "\(products.path):/usr/bin:/bin"]) { $1 }.sorted {
      $0.key < $1.key
    }
    .map { "export \($0.key)='\($0.value)'" }
    process = try LaunchedExecutable(
      executableAt: "/bin/sh", arguments: ["-c", (["set -eu"] + exports + [script]).joined(separator: "\n")],
      outputIn: directory, keeping: directory)
  }

  /// The status the shell exited with. One still running after the test wait limit is killed with its group first.
  func exitStatus() async throws -> Int32 {
    if (try? await eventually { !process.isRunning }) == nil { killGroup() }
    return try await process.exitStatus()
  }

  deinit { killGroup() }

  /// Only while the shell runs, so that its id still names its group and no other.
  private func killGroup() {
    let group = process.processIdentifier
    if process.isRunning, getpgid(group) == group { kill(-group, SIGKILL) }
  }
}

/// `script` in a ``Shell``, run to its exit, which must be 0: what it wrote.
func ran(_ script: String, _ variables: [String: String]) async throws -> String {
  let directory = try TemporaryDirectory()
  let shell = try Shell(script, variables, outputIn: directory)
  let status = try await shell.exitStatus()
  try #require(status == 0, "\(script)\n\(shell.process.output)")
  return shell.process.output
}

/// A development fleet made with `fleet init`, and its coordinator, running and holding the first roster, its
/// checkpoint and the authority's prekey. `variables` names them to a shell: `F` the fleet directory, `C` the
/// coordinator's state directory and `URL` its address. The coordinator listens on `host`, as `serve --host` takes it,
/// or on its default address.
struct ServedFleet {
  let root: TemporaryDirectory
  let coordinator: LaunchedExecutable
  let url: String
  let variables: [String: String]

  init(host: String? = nil) async throws {
    root = try TemporaryDirectory()
    let coordinatorState = try TemporaryDirectory()
    var variables = ["F": root.file("fleet"), "C": coordinatorState.path]
    _ = try await ran(#"cerebryte-dev fleet init --dir "$F" --coordinator-state-dir "$C""#, variables)
    coordinator = try LaunchedExecutable(
      "cerebryte-coordinator",
      arguments: ["serve", "--state-dir", coordinatorState.path, "--port", "0"]
        + (host.map { ["--host", $0] } ?? []),
      outputIn: root, keeping: coordinatorState)
    let address = try #require(
      try await coordinator.lines { !$0.listeningAddresses.isEmpty }.listeningAddresses.first)
    // The server writes an IPv6 address without brackets, before its port.
    let port = try #require(address.split(separator: ":").last)
    url = host.map { "http://\($0.contains(":") ? "[\($0)]" : $0):\(port)" } ?? "http://\(address)"
    variables["URL"] = url
    _ = try await ran(
      """
      curl -fsS -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
        --data-binary @"$F/roster-1.cbo" "$URL/roster"
      curl -fsS -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
        --data-binary @"$F/checkpoint-1.cbo" "$URL/roster/checkpoint"
      cerebryte-dev enrollment prekey --dir "$F" --send --coordinator "$URL"
      """, variables)
    self.variables = variables
  }
}

/// A node and an operator device enroll as getting-started.md shows, each under an id from `random-id` given to the
/// token and to the device's own `enroll`, and each is listed under that id in the roster it adopts.
@Test(.timeLimit(.minutes(1))) func theDocumentedPipesEnrollUnderARandomID() async throws {
  let fleet = try await ServedFleet()
  let workerState = try TemporaryDirectory()
  let clientState = try TemporaryDirectory()
  var variables = fleet.variables
  variables["W"] = workerState.path
  let worker = try LaunchedExecutable(
    "cerebryte-worker", arguments: ["run", "--state-dir", workerState.path, "--coordinator", fleet.url],
    outputIn: fleet.root)
  try await worker.lines { $0.contains { $0.message == "awaiting_enrollment" } }
  let nodeOutput = try await ran(
    """
    id=$(cerebryte-dev enrollment random-id)
    echo "id=$id"
    cerebryte-dev enrollment token --dir "$F" --id "$id" --label macos --send --coordinator "$URL" \
      | cerebryte-worker enroll --state-dir "$W" --bundle - --node-id "$id" --software-key --time-server 127.0.0.1
    """, variables)
  #expect(
    nodeOutput.contains("clock_offset: warn: no answer from 127.0.0.1 (given with --time-server)"),
    "\(nodeOutput)")
  let node = try #require(ShownRequest(nodeOutput))
  try await approve(node, variables)
  let completed = try await worker.lines { $0.contains { $0.message == "enrollment_completed" } }
  #expect(completed.first { $0.message == "enrollment_completed" }?.metadata["node_id"] == node.id)

  let clientOutput = try TemporaryDirectory()
  variables["S"] = clientState.path
  let client = try Shell(
    """
    id=$(cerebryte-dev enrollment random-id)
    echo "id=$id"
    cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$id" --tier routine --send \
      --coordinator "$URL" | cerebryte enroll --state-directory "$S" --bundle - --id "$id" --software-key
    """, variables, outputIn: clientOutput
  )
  try await eventually { ShownRequest(client.process.output) != nil || !client.process.isRunning }
  let device = try #require(ShownRequest(client.process.output), "\(client.process.output)")
  try await approve(device, variables)
  #expect(try await client.exitStatus() == 0, "\(client.process.output)")
  #expect(
    client.process.output.contains(
      "Enrolled as \(device.id), an operator device, at roster version 3, with relay marks: none."))

  #expect(node.id != device.id)
  for id in [node.id, device.id] {
    #expect(
      id.count == EnrollmentGrant.randomIDLength && id.allSatisfy(EnrollmentGrant.randomIDAlphabet.contains))
  }
  try await worker.stop()
  try await fleet.coordinator.stop()
}

/// A device given a mistyped id sends a request the authority refuses, naming the id the token is for and saying to
/// issue a new token: the refused request used up the coordinator's one slot for the token, so the same bundle sent
/// again under the right id is `token_used`. A new token for the right id then enrolls, from a fresh state directory,
/// as docs/cli.md says.
@Test(.timeLimit(.minutes(1))) func aMistypedIDIsRecoveredWithANewTokenNotTheSameBundle() async throws {
  let fleet = try await ServedFleet()
  let mistypedState = try TemporaryDirectory()
  let resentState = try TemporaryDirectory()
  let freshState = try TemporaryDirectory()
  let output = try TemporaryDirectory()
  var variables = fleet.variables
  variables["S"] = mistypedState.path
  variables["T"] = resentState.path
  let refused = output.file("refused")
  variables["REFUSED"] = refused
  // The shell waits, a bounded while, for the test to mark that the authority has refused the mistyped request.
  let shell = try Shell(
    """
    id=$(cerebryte-dev enrollment random-id)
    case "$id" in *0) mistyped="${id%?}1" ;; *) mistyped="${id%?}0" ;; esac
    echo "id=$id"
    bundle=$(cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$id" --tier routine --send \
      --coordinator "$URL")
    printf '%s\n' "$bundle" | cerebryte enroll --state-directory "$S" --bundle - --id "$mistyped" --software-key &
    waiting=$!
    tries=0
    until [ -e "$REFUSED" ]; do
      tries=$((tries + 1))
      [ "$tries" -le 300 ] || exit 3
      sleep 0.1
    done
    resent=0
    printf '%s\n' "$bundle" | cerebryte enroll --state-directory "$T" --bundle - --id "$id" --software-key \
      || resent=$?
    echo "resent=$resent"
    kill "$waiting"
    """, variables, outputIn: output)
  try await eventually { ShownRequest(shell.process.output) != nil || !shell.process.isRunning }
  let mistyped = try #require(ShownRequest(shell.process.output), "\(shell.process.output)")
  let pending = try await ran(
    #"cerebryte-dev enrollment pending --dir "$F" --send --coordinator "$URL""#, variables)
  #expect(
    pending.contains(
      "Refused:  \(mistyped.requestID) (payload_unseal_failed; the token is for \(mistyped.id); issue a new token)"
    ),
    "\(pending)")
  try #require(FileManager.default.createFile(atPath: refused, contents: nil))
  #expect(try await shell.exitStatus() == 0, "\(shell.process.output)")
  #expect(shell.process.output.contains("resent=1"), "\(shell.process.output)")
  #expect(shell.process.output.contains("token_used"), "\(shell.process.output)")

  variables["ID"] = mistyped.id
  variables["U"] = freshState.path
  let recovered = try Shell(
    """
    echo "id=$ID"
    cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$ID" --tier routine --send \
      --coordinator "$URL" | cerebryte enroll --state-directory "$U" --bundle - --id "$ID" --software-key
    """, variables, outputIn: try TemporaryDirectory()
  )
  try await eventually { ShownRequest(recovered.process.output) != nil || !recovered.process.isRunning }
  let device = try #require(ShownRequest(recovered.process.output), "\(recovered.process.output)")
  try await approve(device, variables)
  #expect(try await recovered.exitStatus() == 0, "\(recovered.process.output)")
  #expect(
    recovered.process.output.contains(
      "Enrolled as \(mistyped.id), an operator device, at roster version 2, with relay marks: none."))
  try await fleet.coordinator.stop()
}

/// The authority takes in the requests the coordinator holds and approves `shown`'s with the last six words it
/// showed, typed on standard input.
func approve(_ shown: ShownRequest, _ variables: [String: String]) async throws {
  var typed = variables
  typed["R"] = shown.requestID
  typed["WORDS"] = shown.lastSix
  _ = try await ran(
    """
    cerebryte-dev enrollment pending --dir "$F" --send --coordinator "$URL"
    printf '%s\\n' "$WORDS" | cerebryte-dev enrollment approve --dir "$F" --request "$R" --send --coordinator "$URL"
    """, typed)
}

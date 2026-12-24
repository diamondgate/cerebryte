import CerebryteEnrollment
import CerebryteTestSupport
import Foundation
import Testing

// The enrollment pipes of docs/getting-started.md, typed into a shell as an operator types them: the built
// `cerebryte-dev`, `cerebryte-coordinator`, `cerebryte-worker` and `cerebryte`, each a real process. Each device's id
// comes from `cerebryte-dev enrollment random-id`, kept in a shell variable and given to both ends of the pipe. The
// keys are software keys, as on a Mac without a Secure Enclave.

/// The id `random-id` drew, the request it was sent as and the 12 words the device showed, from its output.
private struct ShownRequest {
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

/// A shell, with the package's executables first on its path and `variables` exported, running `script`.
private func shell(
  _ script: String, _ variables: [String: String], outputIn directory: TemporaryDirectory
) throws -> LaunchedExecutable {
  let products = URL(fileURLWithPath: try LaunchedExecutable.path(of: "cerebryte-dev"))
    .deletingLastPathComponent()
  let exports = variables.merging(["PATH": "\(products.path):/usr/bin:/bin"]) { $1 }.sorted {
    $0.key < $1.key
  }
  .map { "export \($0.key)='\($0.value)'" }
  return try LaunchedExecutable(
    executableAt: "/bin/sh", arguments: ["-c", (["set -eu"] + exports + [script]).joined(separator: "\n")],
    outputIn: directory, keeping: directory)
}

/// `script` in a ``shell(_:_:outputIn:)``, run to its exit, which must be 0: what it wrote.
private func ran(_ script: String, _ variables: [String: String]) async throws -> String {
  let directory = try TemporaryDirectory()
  let process = try shell(script, variables, outputIn: directory)
  let status = try await process.exitStatus()
  try #require(status == 0, "\(script)\n\(process.output)")
  return process.output
}

/// A node and an operator device enroll as getting-started.md shows, each under an id from `random-id` given to the
/// token and to the device's own `enroll`, and each is listed under that id in the roster it adopts.
@Test(.timeLimit(.minutes(1))) func theDocumentedPipesEnrollUnderARandomID() async throws {
  let root = try TemporaryDirectory()
  let coordinatorState = try TemporaryDirectory()
  let workerState = try TemporaryDirectory()
  let clientState = try TemporaryDirectory()
  var variables = ["F": root.file("fleet"), "C": coordinatorState.path, "W": workerState.path]
  _ = try await ran(#"cerebryte-dev fleet init --dir "$F" --coordinator-state-dir "$C""#, variables)

  let coordinator = try LaunchedExecutable(
    "cerebryte-coordinator", arguments: ["serve", "--state-dir", coordinatorState.path, "--port", "0"],
    outputIn: root)
  let address = try #require(
    try await coordinator.lines { !$0.listeningAddresses.isEmpty }.listeningAddresses.first)
  let url = "http://\(address)"
  variables["URL"] = url
  _ = try await ran(
    """
    curl -fsS -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
      --data-binary @"$F/roster-1.cbo" "$URL/roster"
    curl -fsS -X PUT -H 'Content-Type: application/vnd.cerebryte.signed-object' \
      --data-binary @"$F/checkpoint-1.cbo" "$URL/roster/checkpoint"
    cerebryte-dev enrollment prekey --dir "$F" --send --coordinator "$URL"
    """, variables)

  let worker = try LaunchedExecutable(
    "cerebryte-worker", arguments: ["run", "--state-dir", workerState.path, "--coordinator", url],
    outputIn: root)
  try await worker.lines { $0.contains { $0.message == "awaiting_enrollment" } }
  let node = try #require(
    ShownRequest(
      try await ran(
        """
        id=$(cerebryte-dev enrollment random-id)
        echo "id=$id"
        cerebryte-dev enrollment token --dir "$F" --id "$id" --label macos --send --coordinator "$URL" \
          | cerebryte-worker enroll --state-dir "$W" --bundle - --node-id "$id" --software-key
        """, variables)))
  try await approve(node, variables)
  let completed = try await worker.lines { $0.contains { $0.message == "enrollment_completed" } }
  #expect(completed.first { $0.message == "enrollment_completed" }?.metadata["node_id"] == node.id)

  let clientOutput = try TemporaryDirectory()
  variables["S"] = clientState.path
  let client = try shell(
    """
    id=$(cerebryte-dev enrollment random-id)
    echo "id=$id"
    cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$id" --tier routine --send \
      --coordinator "$URL" | cerebryte enroll --state-directory "$S" --bundle - --id "$id" --software-key
    """, variables, outputIn: clientOutput)
  try await eventually { ShownRequest(client.output) != nil || !client.isRunning }
  let device = try #require(ShownRequest(client.output), "\(client.output)")
  try await approve(device, variables)
  #expect(try await client.exitStatus() == 0, "\(client.output)")
  #expect(client.output.contains("Enrolled as \(device.id), an operator device, at roster version 3."))

  #expect(node.id != device.id)
  for id in [node.id, device.id] {
    #expect(
      id.count == EnrollmentGrant.randomIDLength && id.allSatisfy(EnrollmentGrant.randomIDAlphabet.contains))
  }
  try await worker.stop()
  try await coordinator.stop()
}

/// The authority takes in the requests the coordinator holds and approves `shown`'s with the last six words it
/// showed, typed on standard input.
private func approve(_ shown: ShownRequest, _ variables: [String: String]) async throws {
  var typed = variables
  typed["R"] = shown.requestID
  typed["WORDS"] = shown.lastSix
  _ = try await ran(
    """
    cerebryte-dev enrollment pending --dir "$F" --send --coordinator "$URL"
    printf '%s\\n' "$WORDS" | cerebryte-dev enrollment approve --dir "$F" --request "$R" --send --coordinator "$URL"
    """, typed)
}

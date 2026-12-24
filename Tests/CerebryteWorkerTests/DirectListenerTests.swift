import CerebryteTestSupport
import Darwin
import Foundation
import Testing

// The coordinator on a listener beyond loopback, bound to an address of this Mac's own, with the built executables as
// real processes, as the enrollment pipes of docs/getting-started.md run them (DocumentedEnrollmentTests). Every
// process is given that address alone, and the coordinator listens there alone, so nothing reaches it over
// loopback. Each process is stopped by its PID, or killed with its shell's group, as the test ends.

/// The coordinator, a worker and an operator device enroll through a direct listener; the device submits a job, the
/// worker claims and runs it, and the device reads its result, verified against its own roster.
@Test(
  .timeLimit(.minutes(1)),
  .enabled(if: addressBeyondLoopback() != nil, "this Mac has no address beyond loopback to listen on"))
func onADirectListenerTheFleetEnrollsAndAJobIsClaimedAndReported() async throws {
  let host = try #require(addressBeyondLoopback())
  // It listens on the one address it was given: nothing answers its port on loopback. A test run beside it may
  // listen on loopback at the same port by chance, so a coordinator on another port is tried once more.
  var fleet = try await ServedFleet(host: host)
  if !connectionIsRefused(onLoopbackPort: try #require(URLComponents(string: fleet.url)?.port)) {
    try await fleet.coordinator.stop()
    fleet = try await ServedFleet(host: host)
  }
  #expect(connectionIsRefused(onLoopbackPort: try #require(URLComponents(string: fleet.url)?.port)))
  let started = fleet.coordinator.lines.filter { $0.message == "listener_started" }
  #expect(started.map(\.metadata) == [["listener": "api", "scope": "direct"]])
  var variables = fleet.variables

  let coordinatorOutput = try await ran(
    """
    id=$(cerebryte-dev enrollment random-id)
    echo "id=$id"
    cerebryte-dev enrollment token --dir "$F" --id "$id" --role coordinator --send --coordinator "$URL" \
      | cerebryte-coordinator enroll --state-dir "$C" --bundle - --node-id "$id" --software-key \
        --time-server 127.0.0.1
    """, variables)
  try await approve(try #require(ShownRequest(coordinatorOutput), "\(coordinatorOutput)"), variables)
  try await fleet.coordinator.lines { $0.contains { $0.message == "enrollment_completed" } }

  let workerState = try TemporaryDirectory()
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
  let node = try #require(ShownRequest(nodeOutput), "\(nodeOutput)")
  try await approve(node, variables)
  try await worker.lines { $0.contains { $0.message == "prekey_published" } }

  let clientState = try TemporaryDirectory()
  variables["S"] = clientState.path
  // The bundle names the coordinator's address, which `enroll` sends to.
  let client = try Shell(
    """
    id=$(cerebryte-dev enrollment random-id)
    echo "id=$id"
    cerebryte-dev enrollment token --dir "$F" --kind operator-device --id "$id" --tier routine --send \
      --coordinator "$URL" | cerebryte enroll --state-directory "$S" --bundle - --id "$id" --software-key
    """, variables, outputIn: try TemporaryDirectory())
  try await eventually { ShownRequest(client.process.output) != nil || !client.process.isRunning }
  try await approve(try #require(ShownRequest(client.process.output), "\(client.process.output)"), variables)
  #expect(try await client.exitStatus() == 0, "\(client.process.output)")

  let submitted = try await ran(
    #"cerebryte submit --state-directory "$S" --coordinator "$URL" --run-seconds 1 --exit-code 0 --wait"#,
    variables)
  #expect(submitted.contains("sealed_to: \(node.id)\n"), "\(submitted)")
  #expect(submitted.contains("state: succeeded (succeeded)\n"), "\(submitted)")
  #expect(
    submitted.contains("result: verified, signed by \(node.id) for attempt 1: succeeded, exit code 0"),
    "\(submitted)")
  try await worker.lines {
    Set($0.filter { $0.message == "session_opened" }.compactMap { $0.metadata["session"] }) == [
      "control", "claim",
    ]
  }
  try await worker.stop()
  try await fleet.coordinator.stop()
}

/// Whether a TCP connection to `port` of 127.0.0.1 is refused, so nothing listens there.
private func connectionIsRefused(onLoopbackPort port: Int) -> Bool {
  let descriptor = socket(AF_INET, SOCK_STREAM, 0)
  guard descriptor >= 0 else { return false }
  defer { close(descriptor) }
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_port = in_port_t(UInt16(port).bigEndian)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  let connected = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
      connect(descriptor, address, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
  return connected != 0 && errno == ECONNREFUSED
}

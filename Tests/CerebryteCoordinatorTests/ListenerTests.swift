import CerebryteCoordinator
import Testing

// The coordinator listens on loopback only, until it has a direct listener (docs/operations.md).

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func onlyALiteralLoopbackAddressIsLoopback() {
  for host in ["127.0.0.1", "127.255.255.254", "127.0.0.0", "127.1.2.3", "::1"] {
    #expect(CoordinatorServer.isLoopback(host), "\(host)")
  }
  for host in [
    "0.0.0.0", "::", "192.168.1.10", "10.0.0.1", "128.0.0.1", "126.0.0.1", "localhost", "", "127.0.0",
    "127.0.0.1.1", "127.0.0.256", "127.0.0.01", "127.0.0.-1", "127.0.0.+1", "127.0.0.1 ", " 127.0.0.1",
    "0x7f.0.0.1", "2130706433", "[::1]", "::ffff:127.0.0.1", "0:0:0:0:0:0:0:1", "127.0.0.1%lo0", "::1%lo0",
    "127.0.0.١",
  ] {
    #expect(!CoordinatorServer.isLoopback(host), "\(host)")
  }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded)
func theApplicationIsNotMadeForAnAddressOffLoopback() throws {
  let coordinator = try Coordinator()
  #expect(throws: CoordinatorServer.NonLoopbackHost(host: "0.0.0.0")) {
    _ = try coordinator.application(.init(host: "0.0.0.0"))
  }
  _ = try coordinator.application(.init(host: "::1"))
}

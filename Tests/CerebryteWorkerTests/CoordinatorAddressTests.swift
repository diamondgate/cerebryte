import CerebryteDeviceEnrollment
import Testing

@testable import CerebryteWorker

/// The worker reaches only a coordinator on its own host, named by a loopback address literal.
@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    ("http://127.0.0.1:23732", "http://127.0.0.1:23732"),
    ("http://127.0.0.1:23732/", "http://127.0.0.1:23732"),
    ("http://127.8.9.10:1", "http://127.8.9.10:1"), ("http://[::1]:23732", "http://[::1]:23732"),
  ])
func aLoopbackAddressIsTaken(given: String, url: String) throws {
  #expect(try CoordinatorAddress(given).url.absoluteString == url)
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func theDefaultAddressIsTheCoordinatorsOwnDefault() throws {
  #expect(try CoordinatorAddress(CoordinatorAddress.standard).url.absoluteString == "http://127.0.0.1:23732")
}

/// A name is not an address: what `localhost` resolves to is not the worker's to vouch for. Shortened, numeric or
/// mapped forms of a loopback address are refused too.
@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    "http://localhost:23732", "http://10.0.0.1:23732", "http://0.0.0.0:23732", "http://192.168.1.5:23732",
    "http://coordinator.example:23732", "http://127.1:23732", "http://2130706433:23732",
    "http://0x7f.0.0.1:23732", "http://[::ffff:127.0.0.1]:23732", "http://[fe80::1%25lo0]:23732",
    "http://[::]:23732",
  ])
func aNonLoopbackAddressIsRefused(given: String) {
  #expect {
    try CoordinatorAddress(given)
  } throws: { error in
    guard case .notLoopback = error as? CoordinatorAddressError else { return false }
    return true
  }
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: ["https://127.0.0.1:23732", "ftp://127.0.0.1:23732", "127.0.0.1:23732", ""])
func anAddressThatIsNotPlainHTTPIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.notHTTP) { try CoordinatorAddress(given) }
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: [
    "http://user@127.0.0.1:23732", "http://user:secret@127.0.0.1:23732", "http://127.0.0.1:23732/api",
    "http://127.0.0.1:23732/?x=1", "http://127.0.0.1:23732/#part",
  ])
func anAddressWithMoreThanAHostAndPortIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.notABaseURL) { try CoordinatorAddress(given) }
}

/// A port is 1 to 65535: none other names a coordinator the worker could reach.
@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: ["http://127.0.0.1:0", "http://127.0.0.1:65536", "http://127.0.0.1:99999", "http://[::1]:0"])
func anAddressWithAPortOutOfRangeIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.portOutOfRange) { try CoordinatorAddress(given) }
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func thePortsAtTheEndsOfTheRangeAreTaken() throws {
  #expect(try CoordinatorAddress("http://127.0.0.1:1").url.port == 1)
  #expect(try CoordinatorAddress("http://127.0.0.1:65535").url.port == 65535)
}

/// A zone id scopes an address to an interface; a loopback address needs none, so a host naming one is refused.
@Test(
  .timeLimit(.minutes(1)), .diagRecorded,
  arguments: ["http://[::1%25lo0]:23732", "http://127.0.0.1%25lo0:23732", "http://[::1%lo0]:23732"])
func aHostWithAZoneIDIsRefused(given: String) {
  #expect {
    try CoordinatorAddress(given)
  } throws: { error in
    switch error as? CoordinatorAddressError {
    case .notLoopback, .notHTTP: true
    default: false
    }
  }
}

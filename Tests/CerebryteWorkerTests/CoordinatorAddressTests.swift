import CerebryteDeviceEnrollment
import Testing

@testable import CerebryteWorker

/// A coordinator is named by an IP address literal: one on this host, or one beyond it.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("http://127.0.0.1:23732", "http://127.0.0.1:23732"),
    ("http://127.0.0.1:23732/", "http://127.0.0.1:23732"),
    ("http://127.8.9.10:1", "http://127.8.9.10:1"), ("http://[::1]:23732", "http://[::1]:23732"),
    ("http://192.168.1.5:23732", "http://192.168.1.5:23732"),
    ("http://10.0.0.1:23732", "http://10.0.0.1:23732"),
    ("http://192.0.2.10:23732/", "http://192.0.2.10:23732"),
    ("http://[2001:db8::10]:23732", "http://[2001:db8::10]:23732"),
  ])
func anAddressLiteralIsTaken(given: String, url: String) throws {
  #expect(try CoordinatorAddress(given).url.absoluteString == url)
}

@Test(.timeLimit(.minutes(1))) func theDefaultAddressIsTheCoordinatorsOwnDefault() throws {
  #expect(try CoordinatorAddress(CoordinatorAddress.standard).url.absoluteString == "http://127.0.0.1:23732")
}

/// Whether the address is on this host, for the tools that reach only a coordinator on it.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("http://127.0.0.1:23732", true), ("http://127.8.9.10:1", true), ("http://[::1]:23732", true),
    ("http://192.168.1.5:23732", false), ("http://[2001:db8::10]:23732", false),
  ])
func anAddressSaysWhetherItIsOnThisHost(given: String, loopback: Bool) throws {
  #expect(try CoordinatorAddress(given).isLoopback == loopback)
}

/// A name is not an address: what it resolves to is not the client's to vouch for, so `localhost` is refused as
/// any other name is. Shortened, numeric or zero-padded forms of an IPv4 address are refused too, since readers
/// disagree on what they mean.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "http://localhost:23732", "http://coordinator.example:23732", "http://studio.local:23732",
    "http://coordinator:23732", "http://127.1:23732", "http://2130706433:23732", "http://0x7f.0.0.1:23732",
    "http://010.0.0.1:23732", "http://192.168.001.005:23732", "http://192.168.1.5.:23732",
    "http://192.168.1.256:23732", "http://[]:23732",
  ])
func aNameOrAnUnclearFormIsRefused(given: String) {
  #expect {
    try CoordinatorAddress(given)
  } throws: { error in
    guard case .notAnAddressLiteral = error as? CoordinatorAddressError else { return false }
    return true
  }
}

/// No coordinator listens on an unspecified, multicast or broadcast address, and an IPv4-mapped IPv6 address is
/// written as the IPv4 address it maps.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "http://0.0.0.0:23732", "http://0.1.2.3:23732", "http://[::]:23732", "http://224.0.0.1:23732",
    "http://239.255.255.250:23732", "http://255.255.255.255:23732", "http://[ff02::1]:23732",
    "http://[::ffff:127.0.0.1]:23732", "http://[::ffff:192.168.1.5]:23732", "http://[::192.168.1.5]:23732",
  ])
func anAddressNoCoordinatorListensOnIsRefused(given: String) {
  #expect {
    try CoordinatorAddress(given)
  } throws: { error in
    guard case .notAUnicastAddress = error as? CoordinatorAddressError else { return false }
    return true
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "https://127.0.0.1:23732", "https://192.168.1.5:23732", "ftp://127.0.0.1:23732", "127.0.0.1:23732",
    "192.168.1.5:23732", "",
  ])
func anAddressThatIsNotPlainHTTPIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.notHTTP) { try CoordinatorAddress(given) }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "http://user@127.0.0.1:23732", "http://user:secret@127.0.0.1:23732",
    "http://user:secret@192.168.1.5:23732",
    "http://127.0.0.1:23732/api", "http://192.168.1.5:23732/api", "http://127.0.0.1:23732/?x=1",
    "http://127.0.0.1:23732/#part",
  ])
func anAddressWithMoreThanAHostAndPortIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.notABaseURL) { try CoordinatorAddress(given) }
}

/// A port is 1 to 65535: none other names a coordinator the client could reach.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "http://127.0.0.1:0", "http://127.0.0.1:65536", "http://127.0.0.1:99999", "http://[::1]:0",
    "http://192.168.1.5:0",
  ])
func anAddressWithAPortOutOfRangeIsRefused(given: String) {
  #expect(throws: CoordinatorAddressError.portOutOfRange) { try CoordinatorAddress(given) }
}

@Test(.timeLimit(.minutes(1))) func thePortsAtTheEndsOfTheRangeAreTaken() throws {
  #expect(try CoordinatorAddress("http://127.0.0.1:1").url.port == 1)
  #expect(try CoordinatorAddress("http://127.0.0.1:65535").url.port == 65535)
}

/// A zone id scopes an address to one of this host's interfaces, which says nothing of where the coordinator is,
/// so a host naming one is refused.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "http://[::1%25lo0]:23732", "http://127.0.0.1%25lo0:23732", "http://[::1%lo0]:23732",
    "http://[fe80::1%25en0]:23732",
  ])
func aHostWithAZoneIDIsRefused(given: String) {
  #expect {
    try CoordinatorAddress(given)
  } throws: { error in
    switch error as? CoordinatorAddressError {
    case .notAnAddressLiteral, .notHTTP: true
    default: false
    }
  }
}

/// Each refusal says what an address must be, naming the host it was given.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      CoordinatorAddressError.notAnAddressLiteral("localhost"),
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: localhost is not "
        + "one (names, localhost among them, are refused)"
    ),
    (
      CoordinatorAddressError.notAnAddressLiteral(""),
      "the coordinator must be named by an IP address, such as 192.0.2.10 or [2001:db8::10]: no host is not "
        + "one (names, localhost among them, are refused)"
    ),
    (
      CoordinatorAddressError.notAUnicastAddress("0.0.0.0"),
      "the coordinator must be named by the address of one host: 0.0.0.0 is an unspecified, multicast, "
        + "broadcast or IPv4-mapped address"
    ),
  ])
func aRefusalSaysWhatTheAddressMustBe(error: CoordinatorAddressError, message: String) {
  #expect(error.description == message)
}

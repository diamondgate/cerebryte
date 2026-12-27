import CerebryteCore
import Testing

@Test(.timeLimit(.minutes(1))) func thisHostsInterfacesAreRead() throws {
  let read = try #require(InterfaceAddresses.read())
  #expect(read.held.contains(.ipv4([127, 0, 0, 1])))
}

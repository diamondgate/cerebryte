import CerebryteProtocol
import Testing

@Test(.timeLimit(.minutes(1)), .diagRecorded) func versionsOrderByMajorThenMinor() {
  #expect(ProtocolVersion(major: 1, minor: 0) < ProtocolVersion(major: 1, minor: 1))
  #expect(ProtocolVersion(major: 1, minor: 9) < ProtocolVersion(major: 2, minor: 0))
  #expect(!(ProtocolVersion(major: 2, minor: 0) < ProtocolVersion(major: 1, minor: 9)))
}

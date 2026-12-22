import Foundation
import HummingbirdTesting
import Testing

// The live test server binds `localhost`, one loopback address. Another listener can hold the same port number on
// the other address family: ports are numbered per family, and any process that binds a port number it chose gets
// it there. The address the tests are given must be the server's even then.

/// A listener on the server's port number on the other loopback address is not taken for the server.
@Test(.timeLimit(.minutes(1)))
func aListenerOnTheServersPortOnTheOtherLoopbackAddressIsNotTakenForIt() async throws {
  let scene = try await CommandScene()
  try await scene.application().test(.live) { client in
    let port = try #require(client.port)
    let decoys = ["127.0.0.1", "::1"].compactMap { listen(on: $0, port: port) }
    let coordinator = try liveServerAddress(port: port)
    // Closed before the command runs, so a command sent to a decoy is refused rather than left unanswered.
    for decoy in decoys { close(decoy) }
    let ran = await scene.run(["metrics"], at: coordinator)
    #expect(ran.status == 0, "\(ran.error)")
  }
}

/// A socket listening on `host`, a loopback address literal, and `port`; nil if `port` is taken there, as it is on
/// the server's own address.
private func listen(on host: String, port: Int) -> Int32? {
  var hints = addrinfo()
  hints.ai_flags = AI_NUMERICHOST
  hints.ai_socktype = SOCK_STREAM
  var found: UnsafeMutablePointer<addrinfo>?
  guard getaddrinfo(host, "\(port)", &hints, &found) == 0, let address = found else {
    Issue.record("\(host) did not resolve")
    return nil
  }
  defer { freeaddrinfo(found) }
  let descriptor = socket(address.pointee.ai_family, SOCK_STREAM, 0)
  guard descriptor >= 0 else {
    Issue.record("no socket for \(host): errno \(errno)")
    return nil
  }
  guard bind(descriptor, address.pointee.ai_addr, address.pointee.ai_addrlen) == 0,
    Darwin.listen(descriptor, 1) == 0
  else {
    let failure = errno
    close(descriptor)
    if failure != EADDRINUSE { Issue.record("\(host) port \(port) did not listen: errno \(failure)") }
    return nil
  }
  return descriptor
}

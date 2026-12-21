import Testing

@testable import CerebryteScrape

// The scrape listener listens on a literal loopback address only, by its own check (docs/operations.md, "Scraping
// the metrics").

@Test(.timeLimit(.minutes(1))) func aLoopbackAddressAndPortAreAccepted() throws {
  let accepted: [(String, String, Int)] = [
    ("127.0.0.1:9464", "127.0.0.1", 9464), ("[::1]:9464", "::1", 9464), ("127.1.2.3:1", "127.1.2.3", 1),
    ("127.0.0.1:65535", "127.0.0.1", 65535),
  ]
  for (text, host, port) in accepted {
    let address = try ScrapeAddress(parsing: text)
    #expect(address.host == host, "\(text)")
    #expect(address.port == port, "\(text)")
    #expect(address.description == text)
  }
}

@Test(.timeLimit(.minutes(1))) func anAddressOffLoopbackIsRefused() {
  let refused = [
    "0.0.0.0:9464", "192.168.1.10:9464", "10.0.0.1:9464", "128.0.0.1:9464", "localhost:9464", "[::]:9464",
    "[::ffff:127.0.0.1]:9464", "[0:0:0:0:0:0:0:1]:9464", "127.0.0.01:9464", ":9464",
    "127.0.0.1%lo0:9464",
  ]
  for text in refused {
    #expect(throws: ScrapeAddress.Refusal.notLoopback(text), "\(text)") { try ScrapeAddress(parsing: text) }
  }
}

@Test(.timeLimit(.minutes(1))) func anAddressNotInTheFormIsRefused() {
  for text in [
    "127.0.0.1", "::1:9464", "[::1]9464", "[::1", "", "127.0.0.1:9464:1", "[::1]:", "[127.0.0.1]:9464",
    "[]:9464",
  ] {
    #expect(throws: ScrapeAddress.Refusal.self, "\(text)") { try ScrapeAddress(parsing: text) }
  }
  #expect(throws: ScrapeAddress.Refusal.malformed("127.0.0.1")) { try ScrapeAddress(parsing: "127.0.0.1") }
  #expect(throws: ScrapeAddress.Refusal.malformed("::1:9464")) { try ScrapeAddress(parsing: "::1:9464") }
  // Brackets are for an IPv6 address only.
  #expect(throws: ScrapeAddress.Refusal.malformed("[127.0.0.1]:9464")) {
    try ScrapeAddress(parsing: "[127.0.0.1]:9464")
  }
}

@Test(.timeLimit(.minutes(1))) func aPortOutOfRangeIsRefused() {
  for port in ["0", "65536", "-1", "+80", "9464x", "", "123456", " 80"] {
    let text = "127.0.0.1:\(port)"
    #expect(throws: ScrapeAddress.Refusal.portOutOfRange(text), "\(text)") {
      try ScrapeAddress(parsing: text)
    }
  }
}

/// The address a test binds is held to loopback too; only its port may be 0, for any free one.
@Test(.timeLimit(.minutes(1))) func aTestsAddressIsHeldToLoopbackToo() throws {
  #expect(try ScrapeAddress(host: "127.0.0.1", port: 0).port == 0)
  #expect(throws: ScrapeAddress.Refusal.notLoopback("0.0.0.0")) {
    try ScrapeAddress(host: "0.0.0.0", port: 0)
  }
}

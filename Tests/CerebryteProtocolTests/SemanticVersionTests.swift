import CerebryteProtocol
import Testing

@Test(.timeLimit(.minutes(1))) func theEngineVersionIsASemanticVersion() throws {
  // Parsing it traps if it is not one.
  #expect(SemanticVersion(SemanticVersion.engine.description) == SemanticVersion.engine)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "0.0.0", "1.2.3", "10.20.30", "0.1.0-dev", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-0.3.7",
    "1.0.0-x.7.z.92", "1.0.0-x-y-z.-", "1.0.0-0a", "1.0.0-alpha+001", "1.0.0+20130313144700",
    "1.0.0-beta+exp.sha.5114f85", "1.0.0+21AF26D3---117B344092BD", "99999999999999999999999.0.0",
  ]
)
func semanticVersionsParse(text: String) throws {
  #expect(try #require(SemanticVersion(text)).description == text)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "v1.2.3", "1.2.3-", "1.2.3+", "1.2.3-01",
    "1.2.3-a..b", "1.2.3+a..b", "1.2.3-a_b", "1.2.3+a+b", " 1.2.3", "1.2.3 ", "1.2.3\n", "-1.2.3",
    "1.2.x", "1..3", "1.2.3-\u{E9}", "\u{FF11}.2.3",
  ]
)
func textThatIsNotASemanticVersionDoesNotParse(text: String) {
  #expect(SemanticVersion(text) == nil)
}

/// Each pair's first is lower by SemVer 2.0.0 precedence (its sections 11.2 to 11.4).
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    ("1.0.0", "2.0.0"), ("2.0.0", "2.1.0"), ("2.1.0", "2.1.1"), ("0.9.0", "0.10.0"), ("0.2.9", "0.2.10"),
    ("9.0.0", "10.0.0"), ("18446744073709551615.0.0", "18446744073709551616.0.0"),
    ("0.2.0-dev", "0.2.0"), ("0.1.9", "0.2.0-dev"), ("1.0.0-alpha", "1.0.0-alpha.1"),
    ("1.0.0-alpha.1", "1.0.0-alpha.beta"), ("1.0.0-alpha.beta", "1.0.0-beta"), ("1.0.0-beta", "1.0.0-beta.2"),
    ("1.0.0-beta.2", "1.0.0-beta.11"), ("1.0.0-beta.11", "1.0.0-rc.1"), ("1.0.0-rc.1", "1.0.0"),
    ("1.0.0-Z", "1.0.0-a"), ("1.0.0-2", "1.0.0-1a"),
  ]
)
func semanticVersionsOrderByPrecedence(lower: String, higher: String) throws {
  let low = try #require(SemanticVersion(lower))
  let high = try #require(SemanticVersion(higher))
  #expect(low < high)
  #expect(!(high < low))
  #expect(low != high)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [("1.0.0+x", "1.0.0"), ("1.0.0+a", "1.0.0+b"), ("1.0.0-rc.1+2", "1.0.0-rc.1+1")]
)
func buildMetadataIsIgnoredInPrecedence(one: String, other: String) throws {
  let first = try #require(SemanticVersion(one))
  let second = try #require(SemanticVersion(other))
  #expect(first == second)
  #expect(!(first < second))
  #expect(!(second < first))
}

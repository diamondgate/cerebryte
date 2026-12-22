import Foundation
import Testing

@testable import cerebryte_tool_catalogue

private let jobsPath = """
    /jobs:
      post:
        operationId: submitJob
        summary: Submit a job
        x-cerebryte-authz:
          permission: jobs.submit
          condition: by-tier
          transport: any
          session: optional
        requestBody:
          $ref: "#/components/requestBodies/SignedObject"
  """

private let healthPath = """
    /health:
      get:
        operationId: getHealth
        summary: Liveness check
        x-cerebryte-authz:
          permission: public
          condition: none
          transport: any
  """

private func spec(_ paths: String...) -> String {
  "paths:\n" + paths.joined(separator: "\n") + "\n"
}

/// The literal the source gives the only operation's summary.
private func summaryLiteral(in source: String) throws -> String {
  let match = try #require(source.firstMatch(of: /summary: (".*"),\n/))
  return String(match.1)
}

@Test(.timeLimit(.minutes(1))) func generatesOneEntryPerOperation() throws {
  let source = try CatalogueGenerator.source(fromYAML: spec(jobsPath, healthPath))

  #expect(source.matches(of: /operationID: "(\w+)"/).map { String($0.1) } == ["getHealth", "submitJob"])
}

@Test(.timeLimit(.minutes(1))) func entryCarriesTheOperationsFacts() throws {
  let source = try CatalogueGenerator.source(fromYAML: spec(jobsPath))

  #expect(
    source.contains(
      """
          CatalogueOperation(
            operationID: "submitJob",
            method: "post",
            path: "/jobs",
            summary: "Submit a job",
            permission: "jobs.submit",
            condition: "by-tier",
            transport: "any",
            session: "optional",
            signedRequest: true),
      """))
}

@Test(.timeLimit(.minutes(1))) func absentSessionAndRequestBodyAreNilAndUnsigned() throws {
  let source = try CatalogueGenerator.source(fromYAML: spec(healthPath))

  #expect(source.contains("session: nil,\n      signedRequest: false),"))
}

@Test(.timeLimit(.minutes(1))) func pathLevelKeysAreNotOperations() throws {
  let shared = healthPath + "\n    parameters:\n      - name: id"

  let source = try CatalogueGenerator.source(fromYAML: spec(shared))

  #expect(source.matches(of: /operationID:/).count == 1)
}

@Test(.timeLimit(.minutes(1))) func missingAuthzIsAnError() {
  let yaml = spec("  /x:\n    get:\n      operationId: getX\n      summary: X")

  #expect(throws: GeneratorError.missing("x-cerebryte-authz", operation: "getX")) {
    try CatalogueGenerator.source(fromYAML: yaml)
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: ["permission", "condition", "transport"])
func missingAuthzFactIsAnError(key: String) {
  let yaml = spec(healthPath.replacing("\(key):", with: "other:"))

  #expect(throws: GeneratorError.missing(key, operation: "getHealth")) {
    try CatalogueGenerator.source(fromYAML: yaml)
  }
}

@Test(.timeLimit(.minutes(1))) func missingOperationIDIsAnError() {
  let yaml = spec(healthPath.replacing("operationId:", with: "other:"))

  #expect(throws: GeneratorError.missing("operationId", operation: "get /health")) {
    try CatalogueGenerator.source(fromYAML: yaml)
  }
}

@Test(.timeLimit(.minutes(1))) func documentWithoutPathsIsAnError() {
  #expect(throws: GeneratorError.noPaths) {
    try CatalogueGenerator.source(fromYAML: "openapi: 3.1.0\n")
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["", " nothing", " [get]"])
func pathItemThatIsNotAMappingIsAnError(item: String) {
  let yaml = spec(healthPath, "  /x:\(item)")

  #expect(throws: GeneratorError.notAMapping(path: "/x")) {
    try CatalogueGenerator.source(fromYAML: yaml)
  }
}

@Test(.timeLimit(.minutes(1)), arguments: ["", " 1", " true", " [required]"])
func sessionThatIsNotAStringIsAnError(value: String) {
  let yaml = spec(healthPath.replacing("transport: any", with: "transport: any\n        session:\(value)"))

  #expect(throws: GeneratorError.notAString("session", operation: "getHealth")) {
    try CatalogueGenerator.source(fromYAML: yaml)
  }
}

@Test(.timeLimit(.minutes(1))) func duplicateOperationIDIsAnError() {
  let other = healthPath.replacing("/health:", with: "/alive:")

  #expect(throws: GeneratorError.duplicateOperationID("getHealth")) {
    try CatalogueGenerator.source(fromYAML: spec(healthPath, other))
  }
}

@Test(.timeLimit(.minutes(1))) func outputIsDeterministic() throws {
  let first = try CatalogueGenerator.source(fromYAML: spec(jobsPath, healthPath))

  #expect(try CatalogueGenerator.source(fromYAML: spec(jobsPath, healthPath)) == first)
  #expect(try CatalogueGenerator.source(fromYAML: spec(healthPath, jobsPath)) == first)
}

@Test(.timeLimit(.minutes(1))) func stringsAreEscaped() throws {
  let yaml = spec(healthPath.replacing("Liveness check", with: #""a \"b\" \\(c)\nd""#))

  let literal = try summaryLiteral(in: CatalogueGenerator.source(fromYAML: yaml))

  #expect(literal == #""a \"b\" \\(c)\nd""#)
  // These escapes mean the same in JSON as in Swift, so decoding the literal gives back the summary.
  #expect(try JSONDecoder().decode(String.self, from: Data(literal.utf8)) == "a \"b\" \\(c)\nd")
}

@Test(.timeLimit(.minutes(1))) func controlCharactersAreEscaped() throws {
  let yaml = spec(healthPath.replacing("Liveness check", with: #""a\r\t\x01\x7f""#))

  let literal = try summaryLiteral(in: CatalogueGenerator.source(fromYAML: yaml))

  #expect(literal == #""a\r\t\u{1}\u{7f}""#)
}

import CerebryteAgent
import Testing

@Test(.timeLimit(.minutes(1))) func schemaHasAdditionalPropertiesFalseAndRequired() throws {
  let schema = String(decoding: try jobTool.inputSchema.encoded(), as: UTF8.self)

  #expect(
    schema == #"{"additionalProperties":false,"properties":{"#
      + #""band":{"description":"Priority band","enum":["interactive","ci","batch","background"],"type":"string"},"#
      + #""job_id":{"description":"The job","maxLength":64,"type":"string"}},"#
      + #""required":["job_id"],"type":"object"}"#)
}

@Test(.timeLimit(.minutes(1))) func schemaDescribesIntegersAndBooleans() throws {
  let schema = String(decoding: try tuneTool.inputSchema.encoded(), as: UTF8.self)

  #expect(
    schema == #"{"additionalProperties":false,"properties":{"#
      + #""dryRun":{"description":"Only preview","type":"boolean"},"#
      + #""limit":{"description":"Queued limit","maximum":50,"minimum":1,"type":"integer"}},"#
      + #""required":["limit"],"type":"object"}"#)
}

@Test(.timeLimit(.minutes(1))) func validateRejectsUnknownKey() {
  let input = JSONValue.object(["job_id": .string("j1"), "force": .bool(true)])

  #expect(problem(jobTool, input) == "unknown parameter: force")
}

@Test(.timeLimit(.minutes(1))) func validateRejectsMissingRequired() {
  #expect(problem(jobTool, .object(["band": .string("ci")])) == "missing required parameter: job_id")
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [JSONValue.string("5"), .number(5.5), .number(5), .bool(true), .null])
func validateRejectsWrongType(value: JSONValue) {
  #expect(problem(tuneTool, .object(["limit": value])) == "limit must be an integer")
}

@Test(.timeLimit(.minutes(1))) func validateRejectsWrongTypeForStringsAndBooleans() {
  #expect(problem(jobTool, .object(["job_id": .integer(1)])) == "job_id must be a string")
  #expect(problem(jobTool, .object(["job_id": .string("j1"), "band": .null])) == "band must be a string")
  #expect(
    problem(tuneTool, .object(["limit": .integer(1), "dryRun": .string("true")]))
      == "dryRun must be a boolean")
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 51, Int64.min, Int64.max])
func validateRejectsOutOfRange(value: Int64) {
  #expect(problem(tuneTool, .object(["limit": .integer(value)])) == "limit must be between 1 and 50")
}

@Test(.timeLimit(.minutes(1))) func validateRejectsEnumOutsideSet() {
  let input = JSONValue.object(["job_id": .string("j1"), "band": .string("urgent")])

  #expect(problem(jobTool, input) == "band must be one of: interactive, ci, batch, background")
}

@Test(.timeLimit(.minutes(1))) func validateRejectsOverlongString() {
  let input = JSONValue.object(["job_id": .string(String(repeating: "j", count: 65))])

  #expect(problem(jobTool, input) == "job_id must be at most 64 characters")
}

/// JSON Schema counts code points, so combining marks cannot stretch one character past the limit.
@Test(.timeLimit(.minutes(1))) func validateCountsStringLengthInCodePoints() {
  let input = JSONValue.object(["job_id": .string("j" + String(repeating: "\u{301}", count: 64))])

  #expect(problem(jobTool, input) == "job_id must be at most 64 characters")
}

@Test(.timeLimit(.minutes(1))) func validateAcceptsGoodInput() {
  let longest = JSONValue.string(String(repeating: "j", count: 64))

  #expect(problem(jobTool, .object(["job_id": longest])) == nil)
  #expect(problem(jobTool, .object(["job_id": .string("j1"), "band": .string("batch")])) == nil)
  #expect(problem(tuneTool, .object(["limit": .integer(1), "dryRun": .bool(false)])) == nil)
  #expect(problem(tuneTool, .object(["limit": .integer(50)])) == nil)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [JSONValue.null, .string(#"{"job_id":"j"#), .array([])])
func validateRejectsNonObject(input: JSONValue) {
  #expect(problem(jobTool, input) == "input must be a JSON object")
}

@Test(.timeLimit(.minutes(1))) func validateComparesParameterNamesByExactScalars() {
  let tool = ToolDefinition(
    name: "t", description: "",
    parameters: [Parameter(name: "Kind", kind: .string(maxLength: 8), required: false, description: "")],
    effect: .read, touchPossible: false)

  #expect(
    problem(tool, .object(["\u{212A}ind": .string("x")])) == "unknown parameter: \u{212A}ind")
  #expect(problem(tool, .object(["Kind": .string("x")])) == nil)
}

@Test(.timeLimit(.minutes(1))) func validateComparesEnumValuesByExactScalars() {
  let tool = ToolDefinition(
    name: "t", description: "",
    parameters: [Parameter(name: "v", kind: .enumeration(["K", "x"]), required: true, description: "")],
    effect: .read, touchPossible: false)

  #expect(problem(tool, .object(["v": .string("\u{212A}")])) == "v must be one of: K, x")
  #expect(problem(tool, .object(["v": .string("K")])) == nil)
}

private let jobTool = ToolDefinition(
  name: "job_show", description: "Show a job",
  parameters: [
    Parameter(name: "job_id", kind: .string(maxLength: 64), required: true, description: "The job"),
    Parameter(
      name: "band", kind: .enumeration(["interactive", "ci", "batch", "background"]), required: false,
      description: "Priority band"),
  ],
  effect: .read, touchPossible: false)

private let tuneTool = ToolDefinition(
  name: "queue_tune", description: "Tune the queue",
  parameters: [
    Parameter(name: "limit", kind: .integer(min: 1, max: 50), required: true, description: "Queued limit"),
    Parameter(name: "dryRun", kind: .boolean, required: false, description: "Only preview"),
  ],
  effect: .signedChange, touchPossible: true)

private func problem(_ tool: ToolDefinition, _ input: JSONValue) -> String? {
  switch tool.validate(input) {
  case .success: nil
  case .failure(let problem): problem.message
  }
}

import CerebryteAgent
import Foundation
import Testing

@Test(.timeLimit(.minutes(1))) func denyBeatsAskBeatsAllow() {
  let allow = rule(.allow, "cancelJob")
  let ask = rule(.ask, "cancelJob")
  let deny = rule(.deny, "cancelJob", source: .session)

  #expect(decide([allow], cancelJob) == .allow(.file))
  #expect(decide([allow, ask], cancelJob) == .ask)
  #expect(decide([allow, ask, deny], cancelJob) == .deny(.session))
}

@Test(.timeLimit(.minutes(1))) func fileAskBeatsSessionAllow() {
  var engine = PermissionEngine(rules: [rule(.ask, "cancelJob")])
  engine.addSessionRule(for: call(cancelJob, [:]), exactArguments: false)

  #expect(engine.decide(call(cancelJob, [:]), definition: cancelJob) == .ask)
}

@Test(.timeLimit(.minutes(1))) func noMatchFollowsEffect() {
  #expect(decide([], unlistedRead) == .allow(nil))
  #expect(decide([], unlistedChange) == .ask)
}

@Test(.timeLimit(.minutes(1))) func builtInRulesAreListedAndApply() {
  let listed = PermissionEngine(rules: []).rules

  #expect(listed.allSatisfy { $0.source == .builtin && $0.match.isEmpty })
  #expect(
    listed.filter { $0.effect == .allow }.map(\.tool)
      == ["fleetHealth", "listNodes", "nodeReport", "listJobs", "getJob", "getPolicy"])
  #expect(listed.filter { $0.effect == .ask }.map(\.tool) == ["submitDiagnostic", "cancelJob"])
  #expect(decide([], listNodes) == .allow(.builtin))
  #expect(decide([], cancelJob) == .ask)
}

/// A tool that changes state is not allowed for bearing the name of a built-in read.
@Test(.timeLimit(.minutes(1))) func builtInAllowsApplyOnlyToReads() {
  let change = tool("getJob", .signedChange)

  #expect(decide([], change) == .ask)
  #expect(decide([rule(.allow, "getJob")], change) == .allow(.file))
}

/// Built-in rules are what applies when the operator has said nothing, so the operator's own rules replace them.
@Test(.timeLimit(.minutes(1))) func operatorRulesComeBeforeBuiltInRules() {
  #expect(decide([rule(.ask, "listNodes")], listNodes) == .ask)
  #expect(decide([rule(.deny, "listNodes")], listNodes) == .deny(.file))
  #expect(decide([rule(.allow, "cancelJob", source: .session)], cancelJob) == .allow(.session))
}

@Test(.timeLimit(.minutes(1))) func matchUsesOnlyCallArguments() {
  let deny = rule(.deny, "submitDiagnostic", ["band": .string("interactive")])

  #expect(decide([deny], submit, ["band": .string("interactive")]) == .deny(.file))
  #expect(decide([deny], submit, ["band": .string("batch")]) == .ask)
  #expect(decide([deny], submit, [:]) == .ask)
}

@Test(.timeLimit(.minutes(1))) func stringsMatchByExactScalars() {
  let kelvin = "\u{212A}"
  let allow = rule(.allow, "cancelJob", ["job_id": .string("K")])
  let nested = rule(.allow, "cancelJob", ["job_id": .array([.object(["K": .string("v")])])])

  #expect(decide([allow], cancelJob, ["job_id": .string("K")]) == .allow(.file))
  #expect(decide([allow], cancelJob, ["job_id": .string(kelvin)]) == .ask)
  #expect(decide([nested], cancelJob, ["job_id": .array([.object([kelvin: .string("v")])])]) == .ask)
  #expect(
    decide([rule(.allow, "cancelJob", ["K": .bool(true)])], cancelJob, [kelvin: .bool(true)]) == .ask)
  #expect(decide([rule(.allow, "K")], tool(kelvin, .signedChange)) == .ask)
}

/// Whoever receives the call may treat canonically equivalent strings as one, so a deny or an ask does too.
@Test(.timeLimit(.minutes(1)), arguments: [RuleEffect.deny, .ask])
func restrictingRulesMatchCanonicallyEqualStrings(effect: RuleEffect) {
  let kelvin = "\u{212A}"
  let restricted: Decision = effect == .deny ? .deny(.file) : .ask
  func decision(_ match: [String: JSONValue], _ input: [String: JSONValue]) -> Decision {
    decide([rule(.allow, "listNodes"), rule(effect, "listNodes", match)], listNodes, input)
  }

  #expect(decision(["node": .string("Kestrel")], ["node": .string("\(kelvin)estrel")]) == restricted)
  #expect(decision(["node": .string("\(kelvin)estrel")], ["node": .string("Kestrel")]) == restricted)
  #expect(decision(["Kind": .string("x")], ["\(kelvin)ind": .string("x")]) == restricted)
  #expect(
    decision(
      ["node": .array([.object(["K": .string("K")])])],
      ["node": .array([.object([kelvin: .string(kelvin)])])]) == restricted)
  #expect(decision(["node": .string("Kestrel")], ["node": .string("kestrel")]) == .allow(.file))
}

@Test(.timeLimit(.minutes(1))) func numbersMatchNumerically() {
  let whole = rule(.allow, "cancelJob", ["job_id": .integer(1)])
  let real = rule(.allow, "cancelJob", ["job_id": .number(2)])
  let large = rule(.allow, "cancelJob", ["job_id": .integer(9_007_199_254_740_993)])

  #expect(decide([whole], cancelJob, ["job_id": .number(1)]) == .allow(.file))
  #expect(decide([real], cancelJob, ["job_id": .integer(2)]) == .allow(.file))
  #expect(decide([whole], cancelJob, ["job_id": .number(1.5)]) == .ask)
  #expect(decide([large], cancelJob, ["job_id": .number(9_007_199_254_740_992)]) == .ask)
}

/// A value of another type cannot be told apart from the rule's, so it never gets past a deny or an ask and
/// never earns an allow.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [JSONValue.integer(5), .null, .bool(true), .array([.string("x")]), .object([:])])
func incomparableArgumentNeverAllows(value: JSONValue) {
  let match: [String: JSONValue] = ["band": .string("interactive")]

  #expect(decide([rule(.deny, "listNodes", match)], listNodes, ["band": value]) == .deny(.file))
  #expect(decide([rule(.ask, "listNodes", match)], listNodes, ["band": value]) == .ask)
  #expect(decide([rule(.allow, "cancelJob", match)], cancelJob, ["band": value]) == .ask)
}

@Test(.timeLimit(.minutes(1))) func inputThatIsNotAnObjectNeverGetsPastAnArgumentRule() {
  let deny = rule(.deny, "listNodes", ["band": .string("interactive")])
  let call = ToolCall(id: "1", name: "listNodes", input: .string("band"))

  #expect(PermissionEngine(rules: [deny]).decide(call, definition: listNodes) == .deny(.file))
}

@Test(.timeLimit(.minutes(1))) func definitionOfAnotherToolNeverAllows() {
  let call = ToolCall(id: "1", name: "removeNode", input: .object([:]))

  #expect(PermissionEngine(rules: []).decide(call, definition: listNodes) == .ask)
  #expect(
    PermissionEngine(rules: [rule(.allow, "removeNode")]).decide(call, definition: listNodes) == .ask)
}

@Test(.timeLimit(.minutes(1))) func touchToolNeverAutoAllowed() {
  let change = tool("setTuning", .signedChange, touch: true)
  let read = tool("listNodes", .read, touch: true)

  #expect(decide([rule(.allow, "setTuning")], change) == .ask)
  #expect(decide([rule(.allow, "setTuning", source: .session)], change) == .ask)
  #expect(decide([], read) == .ask)
  #expect(decide([rule(.deny, "setTuning")], change) == .deny(.file))
}

@Test(.timeLimit(.minutes(1))) func sessionRuleForTheToolMatchesAnyArguments() {
  var engine = PermissionEngine(rules: [])
  engine.addSessionRule(for: call(cancelJob, ["job_id": .string("j1")]), exactArguments: false)

  #expect(
    engine.decide(call(cancelJob, ["job_id": .string("j2")]), definition: cancelJob) == .allow(.session))
  #expect(engine.decide(call(submit, [:]), definition: submit) == .ask)
  #expect(engine.rules.last == engine.rules.first { $0.source == .session })
}

@Test(.timeLimit(.minutes(1))) func sessionRuleExactArgumentsMatchesOnlyThoseArguments() {
  var engine = PermissionEngine(rules: [])
  engine.addSessionRule(for: call(cancelJob, ["job_id": .string("j1")]), exactArguments: true)

  func decision(_ input: [String: JSONValue]) -> Decision {
    engine.decide(call(cancelJob, input), definition: cancelJob)
  }
  #expect(decision(["job_id": .string("j1")]) == .allow(.session))
  #expect(decision(["job_id": .string("j2")]) == .ask)
  #expect(decision(["job_id": .string("j1"), "force": .bool(true)]) == .ask)
  #expect(decision([:]) == .ask)
}

@Test(.timeLimit(.minutes(1))) func sessionRuleForNoArgumentsDoesNotWidenToTheTool() {
  var engine = PermissionEngine(rules: [])
  engine.addSessionRule(for: call(submit, [:]), exactArguments: true)

  #expect(engine.decide(call(submit, [:]), definition: submit) == .allow(.session))
  #expect(engine.decide(call(submit, ["band": .string("ci")]), definition: submit) == .ask)
}

@Test(.timeLimit(.minutes(1)), arguments: [true, false])
func sessionRuleIsNotAddedForInputThatIsNotAnObject(exactArguments: Bool) {
  var engine = PermissionEngine(rules: [])
  engine.addSessionRule(
    for: ToolCall(id: "1", name: "cancelJob", input: .null), exactArguments: exactArguments)

  #expect(engine.rules.allSatisfy { $0.source == .builtin })
}

@Test(.timeLimit(.minutes(1))) func rulesFileRoundTrips() throws {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/tui-permissions.json"
    let rules = [
      rule(.deny, "submitDiagnostic", ["band": .string("interactive")]),
      rule(.allow, "cancelJob"),
    ]

    let written = try RulesFile.save(
      rules + [rule(.allow, "listJobs", source: .session), rule(.ask, "getJob", source: .builtin)],
      to: path, definitions: [cancelJob, submit])

    // What was written, for a caller to know the file by without reading it again.
    #expect(written == FileManager.default.contents(atPath: path))

    let saved = try RulesFile.load(at: path)
    #expect(saved == rules)
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    let names = try FileManager.default.contentsOfDirectory(atPath: directory)
    #expect(names == ["tui-permissions.json"])

    try RulesFile.save([], to: path, definitions: [])
    let emptied = try RulesFile.load(at: path)
    #expect(emptied == [])
  }
}

@Test(.timeLimit(.minutes(1))) func rulesFileReadsTheDocumentedFormat() throws {
  let text = #"{"rules":[{"effect":"deny","tool":"submitDiagnostic","match":{"band":"interactive"}}]}"#

  #expect(
    try loaded(text) == [rule(.deny, "submitDiagnostic", ["band": .string("interactive")])])
}

@Test(.timeLimit(.minutes(1))) func missingRulesFileHasNoRules() throws {
  try withTemporaryDirectory { directory in
    let rules = try RulesFile.load(at: "\(directory)/absent")
    #expect(rules == [])
  }
}

@Test(.timeLimit(.minutes(1)), arguments: [0o640, 0o604, 0o400, 0o700])
func rulesFileRefusesGroupReadable(mode: Int) throws {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/rules"
    try write(#"{"rules":[]}"#, to: path, mode: mode)

    #expect(throws: RulesFileError.insecureMode(path)) { try RulesFile.load(at: path) }
  }
}

@Test(.timeLimit(.minutes(1)), .enabled(if: getuid() != 0)) func rulesFileRefusesAnotherOwner() {
  // A file every system has and root owns.
  #expect(throws: RulesFileError.notOwned("/etc/hosts")) { try RulesFile.load(at: "/etc/hosts") }
}

@Test(.timeLimit(.minutes(1))) func symlinkIsRefused() throws {
  try withTemporaryDirectory { directory in
    let target = "\(directory)/target"
    let link = "\(directory)/link"
    try write(#"{"rules":[]}"#, to: target, mode: 0o600)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

    #expect(throws: RulesFileError.malformed("not a regular file")) { try RulesFile.load(at: link) }
  }
}

@Test(.timeLimit(.minutes(1))) func rulesFileRefusesDirectories() throws {
  try withTemporaryDirectory { directory in
    #expect(throws: RulesFileError.malformed("not a regular file")) { try RulesFile.load(at: directory) }
  }
}

/// Opening a pipe nothing writes to would wait for a writer.
@Test(.timeLimit(.minutes(1))) func fifoIsRefusedWithoutBlocking() throws {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/pipe"
    try #require(mkfifo(path, 0o600) == 0)

    #expect(throws: RulesFileError.malformed("not a regular file")) { try RulesFile.load(at: path) }
  }
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"{"rules":[],"rules":[{"effect":"deny","tool":"a"}]}"#,
    #"{"rules":[{"effect":"allow","effect":"deny","tool":"a"}]}"#,
    #"{"rules":[{"effect":"allow","\u0065ffect":"deny","tool":"a"}]}"#,
    #"{"rules":[{"effect":"deny","tool":"a","match":{"x":[{"k":1,"k":2}]}}]}"#,
  ])
func duplicateKeyRefusesRulesFile(text: String) {
  #expect(throws: RulesFileError.malformed("duplicate key")) { try loaded(text) }
}

/// The decoded object would keep only one of two canonically equivalent keys, such as "K" and the Kelvin sign.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    #"{"rules":[{"effect":"deny","tool":"a","match":{"K":"x","\u212A":"y"}}]}"#,
    "{\"rules\":[{\"effect\":\"deny\",\"tool\":\"a\",\"match\":{\"K\":1,\"\u{212A}\":2}}]}",
    #"{"rules":[{"effect":"deny","tool":"a","match":{"\u00e9":1,"e\u0301":2}}]}"#,
  ])
func canonicallyEqualKeysRefuseRulesFile(text: String) {
  #expect(throws: RulesFileError.malformed("duplicate key")) { try loaded(text) }
}

/// A repeated value, a key in another object, or a key that merely looks alike is no repeat.
@Test(.timeLimit(.minutes(1))) func keysThatOnlyLookAlikeAreNotDuplicates() throws {
  let text =
    #"{"rules":[{"effect":"deny","tool":"a","match":{"K":"K","\u041A":"K"}},{"effect":"deny","tool":"a"}]}"#

  let rules = try loaded(text)
  #expect(rules.count == 2)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "", "not json", "[]", "{}", #"{"rules":{}}"#, #"{"rules":[],"extra":1}"#, #"{"rules":["deny"]}"#,
    #"{"rules":[{"effect":"permit","tool":"a"}]}"#,
    #"{"rules":[{"effect":"allow"}]}"#,
    #"{"rules":[{"effect":"allow","tool":""}]}"#,
    #"{"rules":[{"effect":"allow","tool":1}]}"#,
    #"{"rules":[{"effect":"allow","tool":"a","match":[]}]}"#,
    // A misspelled "match" would otherwise allow the whole tool.
    #"{"rules":[{"effect":"allow","tool":"a","mach":{"band":"ci"}}]}"#,
  ])
func rulesFileRefusesMalformedContents(text: String) {
  #expect {
    try loaded(text)
  } throws: { error in
    guard case .malformed(let reason) = error as? RulesFileError else { return false }
    return reason.count < 100
  }
}

/// Nesting is bounded by the decoder, so a small file cannot exhaust the stack.
@Test(.timeLimit(.minutes(1)), arguments: [500, 30_000])
func rulesFileRefusesDeepNesting(depth: Int) {
  let nested = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)

  #expect {
    try loaded(#"{"rules":\#(nested)}"#)
  } throws: { error in
    guard case .malformed = error as? RulesFileError else { return false }
    return true
  }
}

@Test(.timeLimit(.minutes(1))) func rulesFileIsBoundedInSize() throws {
  let long = String(repeating: "a", count: 1 << 16)

  #expect(throws: RulesFileError.malformed("longer than 65536 bytes")) {
    try loaded(#"{"rules":[{"effect":"deny","tool":"\#(long)"}]}"#)
  }
  try withTemporaryDirectory { directory in
    let path = "\(directory)/rules"
    #expect(throws: RulesFileError.malformed("longer than 65536 bytes")) {
      try RulesFile.save([rule(.deny, long)], to: path, definitions: [])
    }
    #expect(!FileManager.default.fileExists(atPath: path))
  }
}

@Test(.timeLimit(.minutes(1))) func rulesFileRefusesAllowOnTouchTool() throws {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/rules"
    let touch = tool("setTuning", .signedChange, touch: true)

    #expect(throws: RulesFileError.allowOnTouchTool("setTuning")) {
      try RulesFile.save([rule(.allow, "setTuning")], to: path, definitions: [touch])
    }
    #expect(!FileManager.default.fileExists(atPath: path))
    try RulesFile.save([rule(.deny, "setTuning")], to: path, definitions: [touch])
  }
}

private let listNodes = tool("listNodes", .read)
private let cancelJob = tool("cancelJob", .signedChange)
private let submit = tool("submitDiagnostic", .signedChange)
private let unlistedRead = tool("showSomething", .read)
private let unlistedChange = tool("changeSomething", .signedChange)

private func tool(_ name: String, _ effect: ToolDefinition.Effect, touch: Bool = false) -> ToolDefinition {
  ToolDefinition(name: name, description: "", parameters: [], effect: effect, touchPossible: touch)
}

private func rule(
  _ effect: RuleEffect, _ tool: String, _ match: [String: JSONValue] = [:], source: RuleSource = .file
) -> PermissionRule {
  PermissionRule(effect: effect, tool: tool, match: match, source: source)
}

private func call(_ definition: ToolDefinition, _ input: [String: JSONValue]) -> ToolCall {
  ToolCall(id: "1", name: definition.name, input: .object(input))
}

private func decide(
  _ rules: [PermissionRule], _ definition: ToolDefinition, _ input: [String: JSONValue] = [:]
) -> Decision {
  PermissionEngine(rules: rules).decide(call(definition, input), definition: definition)
}

private func loaded(_ text: String) throws -> [PermissionRule] {
  try withTemporaryDirectory { directory in
    let path = "\(directory)/rules"
    try write(text, to: path, mode: 0o600)
    return try RulesFile.load(at: path)
  }
}

private func write(_ text: String, to path: String, mode: Int) throws {
  try Data(text.utf8).write(to: URL(fileURLWithPath: path))
  try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

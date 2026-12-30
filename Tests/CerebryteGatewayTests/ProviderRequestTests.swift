import CerebryteProtocol
import Foundation
import Synchronization
import Testing

@testable import CerebryteGateway

// The `anthropic-messages` rules (docs/spec/gateway.md, "The provider request"): each one both ways, from a request
// a client sends, changed one member at a time.

private let prices = ModelPrices(input: 1, output: 2, cacheWrite: 3, cacheRead: 4)
private let efforts = ["low", "medium", "high"]
private let route = ModelRoute(
  name: "claude-opus", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000, prices: prices,
  versions: ["2023-06-01"], betas: ["beta-a", "beta-b"], efforts: efforts)
private let falling = ModelRoute(
  name: "claude-falling", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000,
  prices: prices,
  versions: ["2023-06-01"], betas: ["server-side-fallback-2026-07-01"], fallbacks: true,
  fallbackPrices: ["model-other": prices], efforts: efforts)

/// The members of a request a client sends, in order, each as JSON text.
private let members: [(String, String)] = [
  ("model", #""model-large""#), ("max_tokens", "1024"), ("stream", "true"),
  ("thinking", #"{"type":"adaptive"}"#), ("output_config", #"{"effort":"high"}"#),
  ("system", #"[{"type":"text","text":"Be brief.","cache_control":{"type":"ephemeral","ttl":"1h"}}]"#),
  (
    "tools",
    #"[{"name":"read_file","description":"Reads a file.","input_schema":{"type":"object","properties":"#
      + #"{"path":{"type":"string","minLength":0.5}}},"strict":true,"eager_input_streaming":false}]"#
  ),
  ("tool_choice", #"{"type":"auto"}"#),
  ("messages", messages()),
]

/// The turns of a request: a question, the provider's answer with a tool call, and the tool's result.
private func messages(
  user: String = #"{"type":"text","text":"Go on.","cache_control":{"type":"ephemeral","ttl":"5m"}}"#,
  assistant: String = #"{"type":"text","text":"Reading.","citations":null}"#,
  result: String = #"[{"type":"text","text":"contents"}]"#
) -> String {
  #"[{"role":"user","content":"Read it."},"#
    + #"{"role":"assistant","content":[{"type":"thinking","thinking":"Plan.","signature":"c2ln"},"#
    + #"{"type":"redacted_thinking","data":"ZGF0YQ=="},\#(assistant),"#
    + #"{"type":"tool_use","id":"toolu_1","name":"read_file","input":{"path":"a","ratio":1.5e-3}}]},"#
    + #"{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":\#(result),"#
    + #""is_error":false,"cache_control":{"type":"ephemeral"}},\#(user)]}]"#
}

/// The request, with each member in `changes` given that text, or left out for nil, and `adding` after them.
private func body(_ changes: [String: String?] = [:], adding: [(String, String)] = []) -> Data {
  var text: [String] = []
  for (name, value) in members {
    let changed = changes[name].map { $0 } ?? value
    if let changed { text.append(#""\#(name)":\#(changed)"#) }
  }
  text += adding.map { #""\#($0.0)":\#($0.1)"# }
  return Data("{\(text.joined(separator: ","))}".utf8)
}

private func refusal(
  _ body: Data, on route: ModelRoute = route, version: String = "2023-06-01", betas: [String] = []
) -> String? {
  do {
    _ = try ProviderRequest.checking(body, on: route, version: version, betas: betas)
    return nil
  } catch {
    return error.detail
  }
}

@Test(.timeLimit(.minutes(1))) func aRequestAClientSendsIsAccepted() throws {
  let request = try ProviderRequest.checking(body(), on: route, version: "2023-06-01", betas: ["beta-b"])
  #expect(request.body == body())
  #expect(request.version == "2023-06-01")
  #expect(request.betas == ["beta-b"])
  #expect(request.route == route)
  // Every optional member left out, and the content and system as strings.
  let least = body([
    "thinking": nil, "output_config": nil, "system": #""Be brief.""#, "tools": nil, "tool_choice": nil,
    "messages": #"[{"role":"user","content":"Hi."}]"#,
  ])
  #expect(refusal(least) == nil)
  #expect(refusal(body(["max_tokens": "1"])) == nil)
  #expect(refusal(body(["max_tokens": "32000"])) == nil)
  #expect(refusal(body(["system": "[]", "tools": "[]"])) == nil)
}

/// The bytes accepted are the bytes received: the request is never parsed into a form that is sent, so spacing,
/// escapes, member order and number spellings all go to the provider as the client wrote them.
@Test(.timeLimit(.minutes(1))) func theBodyAcceptedIsTheBodyReceivedByteForByte() throws {
  let text =
    "{ \"stream\" : true ,\n\t\"\\u006dodel\": \"model-large\", \"max_tokens\": 1024,"
    + " \"messages\": [ {\"content\": \"caf\\u00e9 \u{1F600} \\/ 1.50E+2\", \"role\": \"user\"} ] }\r\n"
  let received = Data(text.utf8)
  let request = try ProviderRequest.checking(received, on: route, version: "2023-06-01", betas: [])
  #expect([UInt8](request.body) == [UInt8](received))
}

/// Only the members a client sends are allowed at the top: every other is refused by name.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    "metadata", "temperature", "top_p", "top_k", "stop_sequences", "service_tier", "container", "mcp_servers",
    "context_management", "inference_geo", "speed",
  ])
func aMemberNotAllowedIsRefusedByName(name: String) {
  #expect(refusal(body(adding: [(name, "1")])) == "unknown_member \(name)")
}

/// A name a detail repeats is 1 to 64 bytes of `[A-Za-z0-9_.-]`, as the provider's own types are; any other is left
/// out, so a detail never carries a long name, markup, a quote, a control character or anything not ASCII.
@Test(.timeLimit(.minutes(1))) func aDetailRepeatsOnlyANameOfLettersDigitsAndPunctuationOfNames() {
  let longest = String(repeating: "a", count: 64)
  #expect(refusal(body(adding: [(longest, "1")])) == "unknown_member \(longest)")
  #expect(refusal(body(adding: [(longest + "a", "1")])) == "unknown_member")
  #expect(refusal(body(adding: [("Server-Tool_2.v1", "1")])) == "unknown_member Server-Tool_2.v1")
  #expect(refusal(body(adding: [(#"a\u0007b"#, "1")])) == "control_member_name")
  for name in [
    "a b", "a*", #"<script>\"x"#, "a<b", "a>b", #"a\"b"#, "a/b", "a:b", "a~b", "a(b)", "a,b", "a'b", "a&b",
    "a;b", "a=b", "a`b", "a!b", "a@b", "a#b", "a%b", "a+b", "a?b", "a[b]", "a{b}", "a|b", "a^b", "a$b",
    #"a\\b"#,
  ] {
    #expect(refusal(body(adding: [(name, "1")])) == "unknown_member", "\(name)")
  }
  #expect(refusal(body(adding: [("", "1")])) == "unknown_member")
  // A non-ASCII member name is refused by the parse; a type is a value, so it may be anything.
  #expect(refusal(body(adding: [("é", "1")])) == "non_ascii_member_name")
  let image = #"{"type":"imagé","source":{}}"#
  #expect(refusal(body(["messages": messages(user: image)])) == "unsupported_content")
  #expect(refusal(body(["messages": messages(user: #"{"type":"image\n"}"#)])) == "unsupported_content")
  let long = #"{"type":"\#(longest)a"}"#
  #expect(refusal(body(["messages": messages(user: long)])) == "unsupported_content")
  let tool = #"[{"type":"wéb","name":"w"}]"#
  #expect(refusal(body(["tools": tool])) == "unsupported_tool")
  #expect(refusal(body(["tools": #"[{"type":"\#(longest)","name":"w"}]"#])) == "unsupported_tool \(longest)")
  #expect(refusal(body(["tools": #"[{"type":{"name":"x"},"name":"w"}]"#])) == "unsupported_tool")
  #expect(refusal(body(["tools": #"[{"type":"<script>\"x","name":"w"}]"#])) == "unsupported_tool")
  #expect(
    refusal(body(["tools": #"[{"type":"web_fetch_20250910","name":"w"}]"#]))
      == "unsupported_tool web_fetch_20250910")
  #expect(refusal(body(["messages": messages(user: #"{"type":"<img>"}"#)])) == "unsupported_content")
}

/// The spec's table of details lists every rule a request is refused for, and no other, so a client reading it knows
/// each token a detail begins with.
@Test(.timeLimit(.minutes(1))) func theSpecListsEveryDetail() throws {
  let text = try String(contentsOf: repositoryFile("docs/spec/gateway.md"), encoding: .utf8)
  var documented: [String] = []
  var inTable = false
  for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
    if line.hasPrefix("| Detail |") {
      inTable = true
      continue
    }
    guard inTable, line.hasPrefix("|") else {
      inTable = false
      continue
    }
    let first = line.split(separator: "|").first.map(String.init) ?? ""
    for token in first.split(separator: "`").enumerated() where token.offset % 2 == 1 {
      documented.append(String(token.element))
    }
  }
  #expect(documented == ProviderBodyRefusal.Rule.allCases.map(\.rawValue))
  // The strict scan's refusals are among them.
  let scanned: [StrictJSONViewError] = [
    .malformedBody, .duplicateMemberName, .nonASCIIMemberName, .controlInMemberName,
  ]
  for error in scanned {
    #expect(ProviderBodyRefusal.Rule(error).rawValue == error.rawValue)
  }
}

/// Each rule of the top-level members, refused with its detail.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (["model": nil], "missing_member model"), (["model": #""model-small""#], "model_not_route"),
    (["model": "1"], "model_not_route"), (["model": #""MODEL-LARGE""#], "model_not_route"),
    (["stream": nil], "stream_required"), (["stream": "false"], "stream_required"),
    (["stream": #""true""#], "stream_required"), (["stream": "1"], "stream_required"),
    (["max_tokens": nil], "missing_member max_tokens"), (["max_tokens": "0"], "max_tokens_out_of_range"),
    (["max_tokens": "32001"], "max_tokens_out_of_range"), (["max_tokens": "-1"], "max_tokens_out_of_range"),
    (["max_tokens": "-0"], "max_tokens_out_of_range"),
    (["max_tokens": "99999999999999999999"], "max_tokens_out_of_range"),
    (["max_tokens": "1.0"], "invalid_member max_tokens"),
    (["max_tokens": "1e3"], "invalid_member max_tokens"),
    (["max_tokens": #""10""#], "invalid_member max_tokens"),
    (["thinking": #"{"type":"enabled","budget_tokens":1024}"#], "invalid_member thinking"),
    (["thinking": #"{"type":"adaptive","display":"summarized"}"#], "invalid_member thinking"),
    (["thinking": #"{"type":"disabled"}"#], "invalid_member thinking"),
    (["thinking": #""adaptive""#], "invalid_member thinking"),
    (
      ["output_config": #"{"effort":"high","format":{"type":"json_schema"}}"#], "invalid_member output_config"
    ),
    (["output_config": #"{"effort":1}"#], "invalid_member output_config"),
    (["output_config": #"{"effort":null}"#], "invalid_member output_config"),
    (["output_config": #"{"effort":["high"]}"#], "invalid_member output_config"),
    (["output_config": #"{"Effort":"high"}"#], "invalid_member output_config"),
    (["output_config": #""high""#], "invalid_member output_config"),
    (["output_config": "{}"], "invalid_member output_config"),
    (["output_config": #"{"format":{"type":"json_schema"}}"#], "invalid_member output_config"),
    (["output_config": #"{"effort":"very high"}"#], "effort_not_allowed"),
    (["output_config": #"{"effort":"max"}"#], "effort_not_allowed"),
    (["output_config": #"{"effort":"HIGH"}"#], "effort_not_allowed"),
    (["output_config": #"{"effort":"high "}"#], "effort_not_allowed"),
    (["output_config": #"{"effort":""}"#], "effort_not_allowed"),
    (["tool_choice": #"{"type":"any"}"#], "invalid_member tool_choice"),
    (["tool_choice": #"{"type":"tool","name":"read_file"}"#], "invalid_member tool_choice"),
    (["tool_choice": #"{"type":"auto","disable_parallel_tool_use":true}"#], "invalid_member tool_choice"),
    (["system": "1"], "invalid_member system"), (["system": "{}"], "invalid_member system"),
    (["system": #"[{"type":"image","source":{}}]"#], "unsupported_content image"),
    (["system": #"[{"type":"text","text":"a","citations":[]}]"#], "invalid_content text"),
    (["system": #"[{"type":"text"}]"#], "invalid_content text"),
    (["system": #"["Be brief."]"#], "unsupported_content"),
    (["tools": "{}"], "invalid_member tools"), (["messages": nil], "missing_member messages"),
    (["messages": #""Hi.""#], "invalid_member messages"),
  ] as [([String: String?], String)])
func aTopLevelMemberOutsideItsRuleIsRefused(changes: [String: String?], detail: String) {
  #expect(refusal(body(changes)) == detail)
}

/// A tool is a client tool: exactly a name, a description and an input schema, `strict` and
/// `eager_input_streaming` if it likes, and never a `type`, which only a tool the provider runs has.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"type":"web_search_20250305","name":"web_search"}"#, "unsupported_tool web_search_20250305"),
    (#"{"type":"custom","name":"a","description":"b","input_schema":{}}"#, "unsupported_tool custom"),
    (#"{"type":"bash_20250124","name":"bash"}"#, "unsupported_tool bash_20250124"),
    (#"{"name":"a","input_schema":{}}"#, "invalid_tool"),
    (#"{"name":"a","description":"b"}"#, "invalid_tool"),
    (#"{"description":"b","input_schema":{}}"#, "invalid_tool"),
    (#"{"name":"a","description":"b","input_schema":"{}"}"#, "invalid_tool"),
    (#"{"name":1,"description":"b","input_schema":{}}"#, "invalid_tool"),
    (#"{"name":"a","description":"b","input_schema":{},"strict":"yes"}"#, "invalid_tool"),
    (#"{"name":"a","description":"b","input_schema":{},"eager_input_streaming":1}"#, "invalid_tool"),
    (
      #"{"name":"a","description":"b","input_schema":{},"cache_control":{"type":"ephemeral"}}"#,
      "invalid_tool"
    ),
    (#"{"name":"a","description":"b","input_schema":{},"defer_loading":true}"#, "invalid_tool"),
    (#""read_file""#, "invalid_tool"),
  ])
func aToolThatIsNotAClientToolIsRefused(tool: String, detail: String) {
  #expect(refusal(body(["tools": "[\(tool)]"])) == detail)
}

@Test(.timeLimit(.minutes(1))) func aToolsInputSchemaIsNotPoliced() {
  let schema = #"{"name":"a","description":"b","input_schema":{"anything":[1,2.5,{"type":null}]}}"#
  #expect(refusal(body(["tools": "[\(schema)]"])) == nil)
}

/// A turn is a role and its content; a user's blocks are text and tool results only, each in its own form.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"[{"role":"system","content":"a"}]"#, "invalid_message"),
    (#"[{"role":"user"}]"#, "invalid_message"),
    (#"[{"content":"a"}]"#, "invalid_message"),
    (#"[{"role":"user","content":"a","name":"x"}]"#, "invalid_message"),
    (#"[{"role":"user","content":1}]"#, "invalid_message"),
    (#"[{"role":1,"content":"a"}]"#, "invalid_message"),
    (#"["Hi."]"#, "invalid_message"),
    (#"[{"role":"user","content":["a"]}]"#, "unsupported_content"),
    (#"[{"role":"user","content":[{"text":"a"}]}]"#, "unsupported_content"),
  ])
func aTurnOutsideItsFormIsRefused(messages: String, detail: String) {
  #expect(refusal(body(["messages": messages])) == detail)
}

@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (
      #"{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}"#,
      "unsupported_content image"
    ),
    (
      #"{"type":"document","source":{"type":"text","media_type":"text/plain","data":"a"}}"#,
      "unsupported_content document"
    ),
    (#"{"type":"search_result","source":"a","title":"b","content":[]}"#, "unsupported_content search_result"),
    (#"{"type":"thinking","thinking":"a","signature":"b"}"#, "unsupported_content thinking"),
    (#"{"type":"tool_use","id":"a","name":"b","input":{}}"#, "unsupported_content tool_use"),
    (#"{"type":"text","text":"a","citations":[]}"#, "invalid_content text"),
    (#"{"type":"text","text":1}"#, "invalid_content text"),
    (#"{"type":"tool_result","content":"a"}"#, "invalid_content tool_result"),
    (#"{"type":"tool_result","tool_use_id":"a"}"#, "invalid_content tool_result"),
    (#"{"type":"tool_result","tool_use_id":1,"content":"a"}"#, "invalid_content tool_result"),
    (
      #"{"type":"tool_result","tool_use_id":"a","content":"b","is_error":"no"}"#,
      "invalid_content tool_result"
    ),
    (#"{"type":"tool_result","tool_use_id":"a","content":1}"#, "invalid_content tool_result"),
    (#"{"type":"tool_result","tool_use_id":"a","content":"b","x":1}"#, "invalid_content tool_result"),
    (
      #"{"type":"tool_result","tool_use_id":"a","content":[{"type":"image","source":{}}]}"#,
      "unsupported_content image"
    ),
    (
      #"{"type":"tool_result","tool_use_id":"a","content":[{"type":"text","text":"b","x":1}]}"#,
      "invalid_content text"
    ),
  ])
func aUserBlockOutsideItsFormIsRefused(block: String, detail: String) {
  #expect(refusal(body(["messages": messages(user: block)])) == detail)
}

@Test(.timeLimit(.minutes(1))) func aToolResultsContentIsAStringOrTextBlocks() {
  #expect(refusal(body(["messages": messages(result: #""contents""#)])) == nil)
  #expect(refusal(body(["messages": messages(result: "[]")])) == nil)
  let cached = #"[{"type":"text","text":"a","cache_control":{"type":"ephemeral","ttl":"1h"}}]"#
  #expect(refusal(body(["messages": messages(result: cached)])) == nil)
}

/// `cache_control` is `{"type": "ephemeral"}`, with a `ttl` of `5m` or `1h` if it likes, wherever it is allowed.
@Test(
  .timeLimit(.minutes(1)),
  arguments: [
    (#"{"type":"ephemeral"}"#, true), (#"{"type":"ephemeral","ttl":"5m"}"#, true),
    (#"{"type":"ephemeral","ttl":"1h"}"#, true), (#"{"type":"persistent"}"#, false),
    (#"{"type":"ephemeral","ttl":"10m"}"#, false), (#"{"type":"ephemeral","ttl":300}"#, false),
    (#"{"type":"ephemeral","scope":"global"}"#, false), (#"{"ttl":"5m"}"#, false), (#""ephemeral""#, false),
    ("null", false),
  ])
func cacheControlIsEphemeralOnly(control: String, allowed: Bool) {
  let detail: String? = allowed ? nil : "invalid_cache_control"
  let text = #"[{"type":"text","text":"a","cache_control":\#(control)}]"#
  #expect(refusal(body(["system": text])) == detail)
  #expect(
    refusal(body(["messages": messages(user: #"{"type":"text","text":"a","cache_control":\#(control)}"#)]))
      == detail)
  let result = #"{"type":"tool_result","tool_use_id":"a","content":"b","cache_control":\#(control)}"#
  #expect(refusal(body(["messages": messages(user: result)])) == detail)
  #expect(refusal(body(["messages": messages(result: text)])) == detail)
}

/// The provider's own blocks in an assistant turn are checked by their type alone, and taken with whatever else
/// they carry; a block of any other type is refused by its type.
@Test(.timeLimit(.minutes(1))) func anAssistantsBlocksAreCheckedByTypeAlone() {
  let carried = #"{"type":"tool_use","id":"a","name":"b","input":{},"caller":{"type":"direct"},"x":[1.5]}"#
  #expect(refusal(body(["messages": messages(assistant: carried)])) == nil)
  #expect(refusal(body(["messages": messages(assistant: #"{"type":"redacted_thinking"}"#)])) == nil)
  for type in [
    "server_tool_use", "web_search_tool_result", "image", "document", "mcp_tool_use", "container_upload",
  ] {
    let block = #"{"type":"\#(type)","id":"a"}"#
    #expect(refusal(body(["messages": messages(assistant: block)])) == "unsupported_content \(type)")
  }
  #expect(refusal(body(["messages": messages(assistant: #"{"text":"a"}"#)])) == "unsupported_content")
  #expect(refusal(body(["messages": messages(assistant: #""a""#)])) == "unsupported_content")
  #expect(refusal(body(["messages": #"[{"role":"assistant","content":"Hello."}]"#])) == nil)
}

/// An effort only from the route's `efforts`, byte for byte, escapes resolved; on a route that lists none, none.
@Test(.timeLimit(.minutes(1))) func anEffortIsOneTheRouteLists() {
  for effort in efforts {
    #expect(refusal(body(["output_config": #"{"effort":"\#(effort)"}"#])) == nil, "\(effort)")
  }
  #expect(refusal(body(["output_config": #"{"effort":"hig\u0068"}"#])) == nil)
  let none = ModelRoute(
    name: "claude-plain", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000,
    prices: prices, versions: ["2023-06-01"], betas: [])
  for effort in efforts + ["max", "xhigh"] {
    #expect(refusal(body(["output_config": #"{"effort":"\#(effort)"}"#]), on: none) == "effort_not_allowed")
  }
  #expect(refusal(body(["output_config": nil]), on: none) == nil)
  #expect(refusal(body(["output_config": #"{"effort":1}"#]), on: none) == "invalid_member output_config")
  let most = ModelRoute(
    name: "claude-most", dialect: .anthropicMessages, model: "model-large", maxTokens: 32_000,
    prices: prices, versions: ["2023-06-01"], betas: [], efforts: ["max"])
  #expect(refusal(body(["output_config": #"{"effort":"max"}"#]), on: most) == nil)
  #expect(refusal(body(), on: most) == "effort_not_allowed")
}

/// `fallbacks` and a `fallback` block only on a route with `fallbacks`, and then `fallbacks` is `"default"`.
@Test(.timeLimit(.minutes(1))) func fallbacksOnlyOnARouteThatAllowsThem() {
  let fallback = #"{"type":"fallback","from":{"model":"model-large"},"to":{"model":"model-other"}}"#
  let handedOver = body(["messages": messages(assistant: fallback)], adding: [("fallbacks", #""default""#)])
  let beta = ["server-side-fallback-2026-07-01"]
  #expect(refusal(handedOver, on: falling, betas: beta) == nil)
  #expect(refusal(body(), on: falling, betas: beta) == nil)
  #expect(refusal(handedOver, on: route) == "fallbacks_not_allowed")
  #expect(
    refusal(body(["messages": messages(assistant: fallback)]), on: route) == "unsupported_content fallback")
  #expect(refusal(body(adding: [("fallbacks", #""default""#)]), on: route) == "fallbacks_not_allowed")
  for value in [#""none""#, #"[{"model":"model-other"}]"#, "true", "null"] {
    #expect(refusal(body(adding: [("fallbacks", value)]), on: falling) == "invalid_member fallbacks")
  }
}

/// The version must be one the route lists, and each beta too; the route lists them, so a fallback beta passes
/// only on a route with `fallbacks`, the one kind of route that may list one.
@Test(.timeLimit(.minutes(1))) func theVersionAndBetasAreTheRoutes() {
  #expect(refusal(body(), version: "2026-10-21") == "version_not_allowed")
  #expect(refusal(body(), version: "") == "version_not_allowed")
  #expect(refusal(body(), betas: ["beta-a", "beta-b"]) == nil)
  #expect(refusal(body(), betas: ["beta-a", "beta-c"]) == "beta_not_allowed")
  #expect(refusal(body(), betas: ["beta-a,beta-c"]) == "beta_not_allowed")
  #expect(refusal(body(), betas: ["server-side-fallback-2026-07-01"]) == "beta_not_allowed")
  #expect(refusal(body(), on: falling, betas: ["beta-a"]) == "beta_not_allowed")
}

/// The body is parsed once, by the strict rules: one value, an object, no member twice, ASCII member names, and
/// at most 64 levels deep. Numbers of any form pass: they are the provider's to read.
@Test(.timeLimit(.minutes(1))) func theBodyIsParsedByTheStrictRules() {
  #expect(refusal(Data(#"{"model":"a","model":"model-large"}"#.utf8)) == "duplicate_member_name")
  #expect(
    refusal(Data(#"{"model":"model-large","\u006dodel":"model-large"}"#.utf8)) == "duplicate_member_name")
  let nested = messages(assistant: #"{"type":"tool_use","id":"a","name":"b","input":{"x":1,"x":2}}"#)
  #expect(refusal(body(["messages": nested])) == "duplicate_member_name")
  let accented = messages(assistant: #"{"type":"tool_use","id":"a","name":"b","input":{"é":1}}"#)
  #expect(refusal(body(["messages": accented])) == "non_ascii_member_name")
  #expect(refusal(Data("[]".utf8)) == "malformed_body")
  #expect(refusal(Data(#""model""#.utf8)) == "malformed_body")
  #expect(refusal(Data("{".utf8)) == "malformed_body")
  #expect(refusal(body() + Data(" {}".utf8)) == "malformed_body")
  #expect(refusal(Data([0xEF, 0xBB, 0xBF]) + body()) == "malformed_body")
  // The body is depth 1, its messages 2, a turn 3, its content 4, a block 5 and its input 6.
  func deep(_ levels: Int) -> Data {
    let input = String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
    return body([
      "messages": messages(assistant: #"{"type":"tool_use","id":"a","name":"b","input":\#(input)}"#)
    ])
  }
  #expect(refusal(deep(64 - 5)) == nil)
  #expect(refusal(deep(64 - 4)) == "malformed_body")
  let numbers = messages(
    assistant: #"{"type":"tool_use","id":"a","name":"b","input":{"a":1.5,"b":-2E-7,"c":1e400}}"#)
  #expect(refusal(body(["messages": numbers])) == nil)
}

/// The strict view reads a value where it stands, each kind as written, escapes resolved, and a signed body is still
/// held to integers.
@Test(.timeLimit(.minutes(1))) func theStrictViewReadsTheValuesScanned() throws {
  let value = try StrictJSONBody.view(Data(#" {"a":[1,2.5,"x\u0041",true,false,null,{}],"b":-0} "#.utf8))
  #expect(value.kind == .object)
  let members = Array(value.members)
  #expect(members.map { $0.name.map { String(decoding: $0, as: UTF8.self) } } == ["a", "b"])
  let elements = Array(members[0].value.elements)
  #expect(elements.map(\.kind) == [.number, .number, .string, .bool, .bool, .null, .object])
  #expect(elements[0].number == "1")
  #expect(elements[1].number == "2.5")
  #expect(elements[2].string(atMost: 2) == Array("xA".utf8))
  #expect(elements[2].string(atMost: 1) == nil)
  #expect(elements[2].isString("xA".utf8))
  #expect(!elements[2].isString("x".utf8))
  #expect(!elements[2].isString("xAB".utf8))
  #expect(!elements[0].isString("1".utf8))
  #expect(elements[3].bool == true)
  #expect(elements[4].bool == false)
  #expect(Array(elements[6].members).isEmpty)
  #expect(members[1].value.number == "-0")
  #expect(value.member("b")?.number == "-0")
  #expect(value.member("c") == nil)
  #expect(Array(members[1].value.elements).isEmpty)
  #expect(throws: StrictJSONBodyError.nonIntegerNumber) {
    try StrictJSONBody.decode([String: Double].self, from: Data(#"{"a":2.5}"#.utf8))
  }
}

/// No member name anywhere in the body has a control byte, and no two in one object are the same ignoring case,
/// in the parts the rules read and in those they do not, such as a tool call's input.
@Test(.timeLimit(.minutes(1))) func everyMemberNameIsPrintableAndUniqueIgnoringCase() throws {
  for name in [#"type\u0000"#, #"a\u001fb"#, #"\u007f"#, #"\t"#, "a\\nb"] {
    let input = messages(assistant: #"{"type":"tool_use","id":"a","name":"b","input":{"\#(name)":1}}"#)
    #expect(refusal(body(["messages": input])) == "control_member_name", "\(name)")
  }
  // 0x7F written as itself is a control byte of a name; any byte below 0x20 written as itself is no JSON at all.
  let raw = { (byte: UInt8) in
    var request = [UInt8](body(["messages": messages(assistant: #"{"type":"text","text":"a","b@":1}"#)]))
    let at = try #require(request.firstIndex(of: UInt8(ascii: "@")))
    request[at] = byte
    return refusal(Data(request))
  }
  #expect(try raw(0x7F) == "control_member_name")
  for byte: UInt8 in [0x00, 0x01, 0x09, 0x0A, 0x1F] { #expect(try raw(byte) == "malformed_body", "\(byte)") }
  #expect(try raw(UInt8(ascii: "c")) == nil)
  let smuggled = messages(assistant: #"{"type":"text","text":"a","type\u0000":"image"}"#)
  #expect(refusal(body(["messages": smuggled])) == "control_member_name")
  let cased = messages(assistant: #"{"type":"text","text":"a","Type":"image"}"#)
  #expect(refusal(body(["messages": cased])) == "duplicate_member_name")
  let input = messages(assistant: #"{"type":"tool_use","id":"a","name":"b","input":{"Path":1,"pATH":2}}"#)
  #expect(refusal(body(["messages": input])) == "duplicate_member_name")
  #expect(refusal(body(adding: [("MODEL", #""model-large""#)])) == "duplicate_member_name")
  let schema =
    #"[{"name":"a","description":"b","input_schema":{"type":"object","Type":"object"}}]"#
  #expect(refusal(body(["tools": schema])) == "duplicate_member_name")
  // Printable ASCII of every kind is a name.
  let printable = messages(assistant: ##"{"type":"tool_use","id":"a","name":"b","input":{" ~!\"#$%":1}}"##)
  #expect(refusal(body(["messages": printable])) == nil)
}

/// Values are compared byte for byte: a string canonically equivalent to the one a rule names, but of other bytes,
/// is not it, since the provider reads the bytes.
@Test(.timeLimit(.minutes(1))) func valuesAreComparedByteForByte() {
  let kelvin = ModelRoute(
    name: "k", dialect: .anthropicMessages, model: "model-K", maxTokens: 32_000, prices: prices,
    versions: ["2023-06-01"], betas: [])
  let request = { (model: String) in
    Data(#"{"model":"\#(model)","max_tokens":1,"stream":true,"messages":[]}"#.utf8)
  }
  #expect(refusal(request("model-K"), on: kelvin) == nil)
  #expect(refusal(request(#"model-\u212A"#), on: kelvin) == "model_not_route")
  #expect(refusal(request("model-\u{212A}"), on: kelvin) == "model_not_route")
  // "thin" + KELVIN SIGN + "ing" is canonically "thinking", but no block type.
  let block = messages(assistant: #"{"type":"thin\u212Aing","thinking":"a","signature":"b"}"#)
  #expect(refusal(body(["messages": block])) == "unsupported_content")
  #expect(refusal(body(), version: "2023-06-01\u{0301}") == "version_not_allowed")
  #expect(refusal(body(["thinking": #"{"type":"adaptive\u0301"}"#])) == "invalid_member thinking")
}

/// What the rules do not read is scanned and never held: a 4 MiB body whose tool schema is two million elements
/// is checked with no more memory than the one copy of its bytes the check reads, where building it as values cost
/// about 75 MiB more. Memory is the process's, which every test running beside this one shares, so the check is
/// measured in a process of its own: this test, run again alone by the runner that runs it.
@Test(.timeLimit(.minutes(1)), .enabled(if: Alone.isPossible))
func whatTheRulesDoNotReadIsNeverHeld() throws {
  guard Alone.isAlone else {
    try Alone.run("whatTheRulesDoNotReadIsNeverHeld")
    return
  }
  let count = 2_000_000
  var schema = #"{"type":"object","enum":["#
  schema.reserveCapacity(count * 2 + 64)
  schema += String(repeating: "0,", count: count - 1) + "0]}"
  let tools = #"[{"name":"a","description":"b","input_schema":\#(schema)}]"#
  let wide = body(["tools": tools])
  #expect(wide.count > 4_000_000)
  let growth = try peakAllocationGrowth { #expect(refusal(wide) == nil) }
  #expect(growth < wide.count * 3 / 2, "grew \(growth) bytes")
}

/// A string the rules do not read is checked where it stands, never copied: a 4 MiB body that is one text block's
/// string is checked with no more memory than the one copy of its bytes the check reads, where decoding the string,
/// and copying it again to check its UTF-8, cost about twice that. Measured alone, as above.
@Test(.timeLimit(.minutes(1)), .enabled(if: Alone.isPossible))
func aLongStringIsCheckedWhereItStands() throws {
  guard Alone.isAlone else {
    try Alone.run("aLongStringIsCheckedWhereItStands")
    return
  }
  let text = String(repeating: "Lorem ipsum dolor sit amet, caf\u{E9} \\u00e9 \\n. ", count: 90_000)
  let long = body(["messages": #"[{"role":"user","content":[{"type":"text","text":"\#(text)"}]}]"#])
  #expect(long.count > 4_000_000)
  let growth = try peakAllocationGrowth { #expect(refusal(long) == nil) }
  #expect(growth < long.count * 3 / 2, "grew \(growth) bytes")
}

/// An object of many names costs a word for each, not a copy of each: a 4 MiB body whose tool schema is one object
/// of some 460 thousand names, each unique ignoring case, is checked with the one copy of its bytes and the set of
/// their hashes, a word each in a table that doubles as it grows, where holding each name cost 25 MiB more.
/// Measured alone, as above.
@Test(.timeLimit(.minutes(1)), .enabled(if: Alone.isPossible))
func manyNamesCostAWordEach() throws {
  guard Alone.isAlone else {
    try Alone.run("manyNamesCostAWordEach")
    return
  }
  let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8)
  var schema = Array(#"{"type":"object""#.utf8)
  schema.reserveCapacity(4_200_000)
  var names = 0
  for a in alphabet {
    for b in alphabet {
      for c in alphabet {
        for d in alphabet where schema.count < 4_150_000 {
          schema += [
            UInt8(ascii: ","), UInt8(ascii: "\""), a, b, c, d, UInt8(ascii: "\""), UInt8(ascii: ":"), 0x30,
          ]
          names += 1
        }
      }
    }
  }
  schema.append(UInt8(ascii: "}"))
  let tools =
    #"[{"name":"a","description":"b","input_schema":"# + String(decoding: schema, as: UTF8.self) + "}]"
  let wide = body(["tools": tools])
  #expect(names > 450_000)
  let growth = try peakAllocationGrowth { #expect(refusal(wide) == nil) }
  #expect(growth < wide.count * 3 / 2 + names * 32, "grew \(growth) bytes")
}

/// A test run again in a process of its own, by the runner that runs this one, `swift test`'s or CI's: its
/// arguments name the test bundle, and a filter picks the one test.
private enum Alone {
  static let variable = "CEREBRYTE_TEST_ALONE"
  static var isAlone: Bool { ProcessInfo.processInfo.environment[variable] == "1" }

  /// Whether the test can run alone: under CI it always runs, so a runner whose arguments are not recognized fails
  /// it rather than skipping it unseen.
  static var isPossible: Bool { runner != nil || ProcessInfo.processInfo.environment["CI"] != nil }

  /// The runner and the arguments before its filter, when it is one that names its bundle.
  static let runner: (URL, [String])? = {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: "--test-bundle-path"), index + 1 < arguments.count,
      let first = arguments.first
    else { return nil }
    let bundle = arguments[index + 1]
    return (
      URL(fileURLWithPath: first),
      ["--test-bundle-path", bundle, bundle, "--testing-library", "swift-testing"]
    )
  }()

  /// Runs the test `name` alone, and records an issue unless it ran and passed.
  static func run(_ name: String) throws {
    let (executable, arguments) = try #require(runner)
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments + ["--filter", name]
    process.environment = ProcessInfo.processInfo.environment.merging([variable: "1"]) { $1 }
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let shown = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(process.terminationStatus == 0, "\(shown)")
    #expect(shown.contains("Test run with 1 test"), "\(shown)")
  }
}

/// How far the bytes the process has allocated, in every malloc zone, rose above where they were while `body` ran,
/// sampled every fifth of a millisecond. Bytes allocated, rather than the pages the process holds: memory let go
/// while a body was built is held by the allocator and used again, so pages would hide what the check allocates.
private func peakAllocationGrowth(_ body: () throws -> Void) throws -> Int {
  let before = allocated()
  let peak = Mutex(before)
  let done = Mutex(false)
  let sampler = Thread {
    while !done.withLock({ $0 }) {
      let now = allocated()
      peak.withLock { $0 = max($0, now) }
      usleep(200)
    }
  }
  sampler.start()
  defer { done.withLock { $0 = true } }
  try body()
  let now = allocated()
  peak.withLock { $0 = max($0, now) }
  return peak.withLock { $0 } - before
}

private func allocated() -> Int {
  var statistics = malloc_statistics_t()
  malloc_zone_statistics(nil, &statistics)
  return Int(statistics.size_in_use)
}

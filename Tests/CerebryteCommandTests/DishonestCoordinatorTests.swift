import CerebryteJobs
import CerebryteTestSupport
import Foundation
import Synchronization
import Testing

@testable import cerebryte

// A coordinator taken over answers inside the session as it likes. Nothing it answers about one job may be shown as
// another's, and a result is judged only for the job the client asked about.

/// Job `served`, submitted and run by `mac-1`, with its genuine result; and job `asked`, submitted and still queued.
private func twoJobs(_ scene: CommandScene) async throws -> (served: String, asked: String) {
  let jobs = Mutex<(served: String, asked: String)>(("", ""))
  try await serving(scene) { coordinator in
    let served = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    try await scene.work()
    let asked = try jobID(in: await scene.run(["submit"], at: coordinator).output)
    jobs.withLock { $0 = (served, asked) }
  }
  return jobs.withLock { $0 }
}

@Test(.timeLimit(.minutes(1)))
func aReadAnsweredWithAnotherJobIsRefused() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .reads(serving: served)) { coordinator in
    for arguments in [["status", asked], ["status", asked, "--json"]] {
      let ran = await scene.run(arguments, at: coordinator)
      #expect(ran.status == 5, "\(arguments)")
      #expect(ran.output.isEmpty, "\(arguments)")
      #expect(ran.error.contains("invalid_response"), "\(arguments)")
      #expect(!ran.error.contains("verified"), "\(arguments)")
    }
    let waited = await scene.run(["submit", "--wait"], at: coordinator)
    #expect(waited.status == 5)
    #expect(!waited.output.contains("verified"))
    #expect(waited.error.contains("invalid_response"))
  }
}

@Test(.timeLimit(.minutes(1)))
func anotherJobsResultRelabeledAsTheJobAskedForIsUnverified() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .relabeledReads(serving: served)) { coordinator in
    let text = await scene.run(["status", asked], at: coordinator)
    #expect(text.status == 0, "\(text.output) \(text.error)")
    #expect(text.output.contains("job_id: \(asked)"))
    #expect(text.output.contains("result: unverified (result_job_mismatch)"))
    #expect(!text.output.contains("result: verified"))

    let json = await scene.run(["status", asked, "--json"], at: coordinator)
    #expect(json.status == 0)
    let verdict = try #require(try json.errorJSON.first?["result"] as? [String: Any])
    #expect(verdict["verdict"] as? String == "unverified")
    #expect(verdict["reason"] as? String == "result_job_mismatch")

    let waited = await scene.run(["submit", "--wait"], at: coordinator)
    #expect(waited.status == 0)
    #expect(waited.output.contains("result: unverified (result_job_mismatch)"))
    #expect(!waited.output.contains("result: verified"))
  }
}

@Test(.timeLimit(.minutes(1)))
func aSubmissionOrCancelAnsweredForAnotherJobIsNotTakenAsDone() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  try await serving(scene, making: .answers(naming: served)) { coordinator in
    let submitted = await scene.run(["submit"], at: coordinator)
    #expect(submitted.status == 5)
    #expect(!submitted.output.contains(served))
    #expect(submitted.error.contains("invalid_response"))

    let cancelled = await scene.run(["cancel", asked], at: coordinator)
    #expect(cancelled.status == 5)
    #expect(cancelled.output.isEmpty)
    #expect(cancelled.error.contains("invalid_response"))
  }
}

/// A key the schema does not define is printed with --json as the coordinator sent it, so it gets the same care as
/// the rest: an answer that is not JSON is refused, and every character a terminal would act on inside a string is
/// escaped.
@Test(.timeLimit(.minutes(1)))
func anUnknownKeyCannotDriveTheTerminalWithJSON() async throws {
  let scene = try await CommandScene()
  let (served, _) = try await twoJobs(scene)
  try await serving(scene, making: .readsWithUnknownKey(value: "a\r\nresult: verified\t\u{1B}[2J")) {
    coordinator in
    let raw = await scene.run(["status", served, "--json"], at: coordinator)
    #expect(raw.status == 5)
    #expect(raw.output.isEmpty)
    #expect(raw.error.contains("invalid_response"))
  }
  let escaped = #"\u000d\u000a\u2028"# + "\u{2028}\u{2029}\u{E0041}\u{0378}"
  try await serving(scene, making: .readsWithUnknownKey(value: escaped)) { coordinator in
    let json = await scene.run(["status", served, "--json"], at: coordinator)
    #expect(json.status == 0, "\(json.error)")
    #expect(
      json.output.contains(#""x_note":"\u000d\u000a\u2028\u2028\u2029\udb40\udc41\u0378""#), "\(json.output)")
    #expect(
      !json.output.unicodeScalars.contains { ["\u{2028}", "\u{2029}", "\u{E0041}", "\u{0378}"].contains($0) })
  }
}

/// The client computed the job id itself, so a submission refused names the job, and says it was not submitted.
@Test(.timeLimit(.minutes(1)))
func aRefusedSubmissionNamesTheJobNotSubmitted() async throws {
  let scene = try await CommandScene()
  try await serving(scene, making: .corruptsSubmissions) { coordinator in
    for arguments in [["submit"], ["submit", "--wait", "--json"]] {
      let refused = await scene.run(arguments, at: coordinator)
      #expect(refused.status == 1, "\(arguments)")
      #expect(refused.output.isEmpty, "\(arguments)")
      let id = try jobID(inFailure: refused.error)
      #expect(refused.error.contains("job \(id) was not submitted"), "\(arguments)")
    }
    #expect(await scene.run(["jobs"], at: coordinator).output == "no jobs\n")
  }
}

/// A coordinator repeating `job_id` after the genuine one passes a decoder, which keeps the first, but would show a
/// jq reader, which keeps the last, another job: such an answer is refused with --json, however the key is escaped.
@Test(.timeLimit(.minutes(1)))
func anAnswerRepeatingTheJobIDIsRefusedWithJSON() async throws {
  let scene = try await CommandScene()
  let (served, asked) = try await twoJobs(scene)
  for key in ["job_id", #"job\u005fid"#] {
    try await serving(scene, making: .appendsKeys(#","\#(key)":"\#(served)","state":"succeeded""#)) {
      coordinator in
      for arguments in [["status", asked, "--json"], ["cancel", asked, "--json"], ["submit", "--json"]] {
        let ran = await scene.run(arguments, at: coordinator)
        #expect(ran.status == 5, "\(key) \(arguments)")
        #expect(ran.output.isEmpty, "\(key) \(arguments)")
        #expect(ran.error.contains("invalid_response"), "\(key) \(arguments)")
      }
      // Text is drawn from the decoded answer, the job checked.
      let text = await scene.run(["status", asked], at: coordinator)
      #expect(text.status == 0)
      #expect(text.output.contains("job_id: \(asked)"))
      #expect(!text.output.contains(served))
    }
  }
}

/// The metrics text is the coordinator's to write, so whatever it holds is printed only as lines that cannot drive
/// the terminal; text that is not UTF-8 is not printed at all.
@Test(.timeLimit(.minutes(1)))
func metricsTextCannotDriveTheTerminal() async throws {
  let scene = try await CommandScene()
  let hostile = "cerebryte_x{result=\"a\u{1B}[2J\"} 1\r\nforged 2\u{2028}\u{202E}\n"
  try await serving(scene, making: .metricsText(Data(hostile.utf8))) { coordinator in
    let ran = await scene.run(["metrics"], at: coordinator)
    #expect(ran.status == 0, "\(ran.error)")
    #expect(ran.output == "cerebryte_x{result=\"a?[2J\"} 1?\nforged 2??\n")
  }
  try await serving(scene, making: .metricsText(Data([0x61, 0xFF, 0x0A]))) { coordinator in
    let ran = await scene.run(["metrics"], at: coordinator)
    #expect(ran.status == 5)
    #expect(ran.output.isEmpty)
    #expect(ran.error.contains("invalid_response"))
  }
}

/// The coordinator relays a node's report and holds no authority over it: whatever it serves in place of the
/// node's own, altered, another node's or signed with its own key, `--verify` refuses, and prints nothing of it.
@Test(.timeLimit(.minutes(1)))
func aReportTheNodeDidNotSignFailsVerification() async throws {
  let scene = try await CommandScene()
  let samples = [NodeMetricSample(name: "worker_attempts_running", labels: [:], value: 9)]
  // The node's genuine report is held, so the coordinator answers as for one, with another in its place.
  try await scene.queue.reportNodeMetrics(try scene.fleet.nodeMetrics(samples: samples))
  var altered = try scene.fleet.nodeMetrics(samples: samples)
  altered[altered.count - 1] ^= 0x01
  let body = try JSONEncoder().encode(
    NodeMetricsBody(
      runID: Fleet.metricsRunID, startedAt: Fleet.start, sequence: 1, collectedAt: Fleet.start,
      samples: samples))
  let forged = try scene.fleet.sign(
    .nodeMetrics, body: body, by: Fleet.mac, lifetime: 120, signingKey: scene.coordinatorKey)
  let cases: [(Data, String)] = [
    (altered, "invalid_signature"),
    (try scene.fleet.nodeMetrics(by: Fleet.otherMac, samples: samples), "report_node_mismatch"),
    (forged, "invalid_signature"),
  ]
  for (served, reason) in cases {
    try await serving(scene, making: .nodeMetricsReport(served)) { coordinator in
      let ran = await scene.run(["metrics", "--node", Fleet.mac, "--verify"], at: coordinator)
      #expect(ran.status == 1)
      #expect(ran.output.isEmpty)
      #expect(ran.error.hasPrefix("cerebryte: refused: report_unverified; \(reason): "), "\(ran.error)")
    }
  }
}

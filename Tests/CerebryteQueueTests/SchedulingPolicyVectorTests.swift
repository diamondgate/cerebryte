import CerebryteProtocol
import Foundation
import Testing

@testable import CerebryteQueue

// Effective scheduling policy vectors (spec/vectors/scheduling-policy.json, docs/spec/job-queue.md, "Tunable
// values"). The file holds no keys, so it is generated deterministically. Regenerate with:
//   CEREBRYTE_WRITE_VECTORS=1 swift test --filter write

@Test(.timeLimit(.minutes(1)), .diagRecorded) func schedulingPolicyVectorsComputeAsSpecified() throws {
  #expect(try SchedulingPolicyVectorFile.load().mismatches() == [])
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func schedulingPolicyVectorsAreTheGeneratorsOutput() throws {
  #expect(
    try SchedulingPolicyVectorFile.encoded(SchedulingPolicyVectorFile.generated())
      == Data(contentsOf: SchedulingPolicyVectorFile.url))
}

@Test(.timeLimit(.minutes(1)), .diagRecorded) func schedulingPolicyVectorsCoverEveryOutcome() throws {
  let file = try SchedulingPolicyVectorFile.load()
  let applied = Set(file.cases.compactMap(\.apply))
  for outcome in ["accepted", "setting_not_tunable", "tuning_out_of_bounds", "invalid_tuning"] {
    #expect(applied.contains(outcome), "no vector applying a tuning with \(outcome)")
  }
  let fallbacks = Set(file.cases.compactMap(\.livenessFallback))
  #expect(
    fallbacks
      == Set([LivenessFallback.adjustedWithinBounds, .boundedDefaults, .engineDefaults].map(\.rawValue)))
}

@Test(
  .timeLimit(.minutes(1)), .diagRecorded, .enabled(if: ProcessInfo.processInfo.environment["CEREBRYTE_WRITE_VECTORS"] == "1")
)
func writeSchedulingPolicyVectors() throws {
  try SchedulingPolicyVectorFile.encoded(SchedulingPolicyVectorFile.generated())
    .write(to: SchedulingPolicyVectorFile.url)
}

// MARK: - File format

struct SchedulingPolicyVectorFile: Codable {
  static let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("spec/vectors/scheduling-policy.json")

  var description: String
  /// Every setting's default.
  var defaults: SchedulingSettings
  /// Every setting's safety range, written as bounds; `max_steps` is the engine's retry limit.
  var safetyRanges: SchedulingBounds
  var cases: [SchedulingPolicyVectorCase]

  enum CodingKeys: String, CodingKey {
    case description, defaults
    case safetyRanges = "safety_ranges"
    case cases
  }

  static func load() throws -> SchedulingPolicyVectorFile {
    try JSONDecoder().decode(SchedulingPolicyVectorFile.self, from: Data(contentsOf: url))
  }

  static func encoded(_ file: SchedulingPolicyVectorFile) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(file) + Data("\n".utf8)
  }

  func mismatches() throws -> [String] {
    var found: [String] = []
    if defaults != QueuePolicy().settings { found.append("defaults differ from the engine's") }
    if safetyRanges != Self.engineSafetyRanges { found.append("safety ranges differ from the engine's") }
    for vectorCase in cases {
      let result = QueuePolicy.effective(
        defaults: QueuePolicy(), bounds: vectorCase.bounds, tuning: vectorCase.tuning)
      if result.policy.settings != vectorCase.effective {
        found.append("\(vectorCase.name): effective values differ")
      }
      if result.livenessFallback?.rawValue != vectorCase.livenessFallback {
        found.append("\(vectorCase.name): expected fallback \(vectorCase.livenessFallback ?? "none")")
      }
      if let tuning = vectorCase.tuning {
        var outcome = "accepted"
        do {
          try tuning.check(against: vectorCase.bounds, defaults: QueuePolicy())
        } catch {
          outcome = error.reason
        }
        if outcome != vectorCase.apply { found.append("\(vectorCase.name): applying gave \(outcome)") }
      } else if vectorCase.apply != nil {
        found.append("\(vectorCase.name): apply without a tuning")
      }
    }
    return found
  }

  static var engineSafetyRanges: SchedulingBounds {
    var bounds = SchedulingBounds()
    for setting in QueuePolicy.settings {
      bounds[keyPath: setting.bound] = TuningBound(
        min: setting.safetyRange.lowerBound, max: setting.safetyRange.upperBound)
    }
    let step = QueuePolicy.retryBackoffSafetyRange
    bounds.retryBackoffSeconds = BackoffBound(
      min: step.lowerBound, max: step.upperBound, maxSteps: Int64(QueuePolicy.maximumRetries))
    return bounds
  }
}

struct SchedulingPolicyVectorCase: Codable {
  var name: String
  var description: String
  /// The roster's `scheduling` object; absent when the roster has none.
  var bounds: SchedulingBounds?
  /// The current tuning's `settings`; absent when none was applied.
  var tuning: SchedulingSettings?
  /// Every setting's value in force.
  var effective: SchedulingSettings
  /// Present when the liveness pair fell back: `bounded_defaults` or `engine_defaults`.
  var livenessFallback: String?
  /// What applying `tuning` under `bounds` gives: "accepted" or a refusal reason. Present with a tuning.
  var apply: String?

  enum CodingKeys: String, CodingKey {
    case name, description, bounds, tuning, effective
    case livenessFallback = "liveness_fallback"
    case apply
  }
}

// MARK: - Generator

extension SchedulingPolicyVectorFile {
  static func generated() -> SchedulingPolicyVectorFile {
    func settings(_ change: (inout SchedulingSettings) -> Void) -> SchedulingSettings {
      var settings = SchedulingSettings()
      change(&settings)
      return settings
    }
    func vector(
      _ name: String, _ description: String, bounds: SchedulingBounds?, tuning: SchedulingSettings?
    ) -> SchedulingPolicyVectorCase {
      let result = QueuePolicy.effective(defaults: QueuePolicy(), bounds: bounds, tuning: tuning)
      var apply: String?
      if let tuning {
        do {
          try tuning.check(against: bounds, defaults: QueuePolicy())
          apply = "accepted"
        } catch {
          apply = error.reason
        }
      }
      return SchedulingPolicyVectorCase(
        name: name, description: description, bounds: bounds, tuning: tuning,
        effective: result.policy.settings,
        livenessFallback: result.livenessFallback?.rawValue, apply: apply)
    }
    let offer = SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 300))
    let liveness = SchedulingBounds(
      nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300),
      nodeLostAfterSeconds: TuningBound(min: 120, max: 900))
    return SchedulingPolicyVectorFile(
      description: [
        "Effective scheduling policy vectors (docs/spec/job-queue.md, Tunable values). For each case, compute",
        "every setting from the defaults, the roster's bounds (absent: no scheduling object) and the current",
        "tuning's settings (absent: none applied): a setting without a bound is its default; otherwise the",
        "tuned value, or the default when the tuning omits it, clamped into the bound and then into the safety",
        "range. Retry steps are clamped one by one, then cut to the bound's max_steps. When the liveness pair",
        "leaves node_lost_after_seconds not greater than node_suspect_after_seconds and both are bounded, lost",
        "becomes suspect plus 1 if its bound and safety range reach that far, and otherwise lost takes the top",
        "of its bound and safety range and suspect that minus 1, but not below the bottom of its own",
        "(liveness_fallback adjusted_within_bounds). When only one is bounded, both take their defaults",
        "clamped as above (bounded_defaults). If the pair still fails, both take their defaults unclamped",
        "(engine_defaults). apply is what a scheduling-tuning object with these settings gives under these",
        "bounds: accepted or the refusal reason.",
      ].joined(separator: " "),
      defaults: QueuePolicy().settings, safetyRanges: engineSafetyRanges,
      cases: [
        vector("no-bounds", "No scheduling bounds and no tuning: every default.", bounds: nil, tuning: nil),
        vector(
          "no-bounds-ignores-tuning", "Without bounds nothing is tunable, so a tuned value is ignored.",
          bounds: nil, tuning: settings { $0.offerTimeoutSeconds = 90 }),
        vector(
          "unbounded-setting-ignores-tuning", "Bounds on the offer timeout only: the queued limit is pinned.",
          bounds: offer, tuning: settings { $0.queuedLimit = 40 }),
        vector(
          "tuned-within-bounds", "A tuned offer timeout inside its bounds.", bounds: offer,
          tuning: settings { $0.offerTimeoutSeconds = 90 }),
        vector(
          "absent-takes-default", "A tuning that leaves the offer timeout out: its default.", bounds: offer,
          tuning: SchedulingSettings()),
        vector(
          "default-clamped-into-bounds", "Bounds above the default: the baseline is the default clamped up.",
          bounds: SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 90, max: 300)), tuning: nil),
        vector(
          "bounds-narrowed-below-tuning", "A roster that narrows the bounds below the tuned value clamps it.",
          bounds: SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 30, max: 45)),
          tuning: settings { $0.offerTimeoutSeconds = 90 }),
        vector(
          "clamp-keeps-other-settings", "One setting clamped; the other tuned value stands.",
          bounds: SchedulingBounds(
            offerTimeoutSeconds: TuningBound(min: 30, max: 45), queuedLimit: TuningBound(min: 1, max: 100)),
          tuning: settings {
            $0.offerTimeoutSeconds = 90
            $0.queuedLimit = 50
          }),
        vector(
          "pinned-by-equal-bounds", "min equal to max pins the queued limit.",
          bounds: SchedulingBounds(queuedLimit: TuningBound(min: 40, max: 40)), tuning: nil),
        vector(
          "safety-range-after-bounds", "Bounds below the safety range: the safety range wins.",
          bounds: SchedulingBounds(offerTimeoutSeconds: TuningBound(min: 1, max: 5)),
          tuning: settings { $0.offerTimeoutSeconds = 5 }),
        vector(
          "below-bounds", "A tuned value below its bound is refused, never clamped.", bounds: offer,
          tuning: settings { $0.offerTimeoutSeconds = 29 }),
        vector(
          "retry-steps-clamped-and-cut", "Each retry wait clamped, then the list cut to max_steps.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 60, max: 3_600, maxSteps: 1)),
          tuning: nil),
        vector(
          "retry-steps-tuned", "Three retries within the bounds.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 3_600, maxSteps: 3)),
          tuning: settings { $0.retryBackoffSeconds = [10, 60, 600] }),
        vector(
          "retry-steps-too-many", "More retries than max_steps allows.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 3_600, maxSteps: 2)),
          tuning: settings { $0.retryBackoffSeconds = [10, 60, 600] }),
        vector(
          "retry-steps-below-safety-range",
          "Retry bounds below the safety range: each default wait is clamped to 0, then raised to 1.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 0, max: 0, maxSteps: 2)),
          tuning: nil),
        vector(
          "retry-step-below-safety-range-refused",
          "A retry wait inside its bounds but below the safety range is refused.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 0, max: 0, maxSteps: 2)),
          tuning: settings { $0.retryBackoffSeconds = [0] }),
        vector(
          "no-retries", "max_steps 0 and an empty list: no infrastructure retries.",
          bounds: SchedulingBounds(retryBackoffSeconds: BackoffBound(min: 10, max: 3_600, maxSteps: 0)),
          tuning: settings { $0.retryBackoffSeconds = [] }),
        vector(
          "liveness-tuned", "Both liveness thresholds tuned, lost after suspect.", bounds: liveness,
          tuning: settings {
            $0.nodeSuspectAfterSeconds = 90
            $0.nodeLostAfterSeconds = 300
          }),
        vector(
          "liveness-lost-raised",
          "Suspect tuned to 200 while lost keeps its default of 180: lost is raised to 201. The tuning itself "
            + "is refused.",
          bounds: liveness, tuning: settings { $0.nodeSuspectAfterSeconds = 200 }),
        vector(
          "liveness-suspect-lowered",
          "Defaults of 60 and 180, lost clamped to 60: lost cannot reach 61, so suspect is lowered to 59.",
          bounds: SchedulingBounds(
            nodeSuspectAfterSeconds: TuningBound(min: 30, max: 100),
            nodeLostAfterSeconds: TuningBound(min: 50, max: 60)),
          tuning: nil),
        vector(
          "liveness-bounded-defaults",
          "Only suspect bounded, tuned to 200 while lost keeps its default of 180: both take their defaults.",
          bounds: SchedulingBounds(nodeSuspectAfterSeconds: TuningBound(min: 30, max: 300)),
          tuning: settings { $0.nodeSuspectAfterSeconds = 200 }),
        vector(
          "liveness-engine-defaults",
          "Lost bounded to at most 50, raised to 60 by its safety range, with suspect unbounded at 60: no pair "
            + "within the bounds works, so both take the engine's defaults.",
          bounds: SchedulingBounds(nodeLostAfterSeconds: TuningBound(min: 30, max: 50)),
          tuning: SchedulingSettings()),
      ])
  }
}

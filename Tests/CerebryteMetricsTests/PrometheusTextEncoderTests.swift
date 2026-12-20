import Foundation
import Testing

@testable import CerebryteMetrics

/// A parser for the text exposition format, version 0.0.4, written from its grammar and strict where the
/// encoder must be: it throws on anything the grammar does not allow.
private struct ParsedExposition {
  struct Sample: Equatable {
    var name: String
    var labels: [String: String]
    var value: Double
  }

  struct Failure: Error, CustomStringConvertible {
    var description: String
  }

  var help: [String: String] = [:]
  var type: [String: String] = [:]
  var samples: [Sample] = []
  /// Family names in the order their HELP lines appear.
  var order: [String] = []

  init(parsing text: String) throws {
    guard text.isEmpty || text.hasSuffix("\n") else { throw Failure(description: "no final line feed") }
    var currentFamily: String?
    for line in text.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
      if line.hasPrefix("# HELP ") {
        let rest = line.dropFirst(7)
        let name = String(rest.prefix { $0 != " " })
        try Self.requireName(name)
        guard help[name] == nil else { throw Failure(description: "second HELP for \(name)") }
        currentFamily = name
        help[name] = try Self.unescape(String(rest.dropFirst(name.count + 1)), quote: false)
        order.append(name)
      } else if line.hasPrefix("# TYPE ") {
        let parts = line.dropFirst(7).split(separator: " ")
        guard parts.count == 2, ["counter", "gauge", "summary", "histogram", "untyped"].contains(parts[1])
        else {
          throw Failure(description: "bad TYPE line \(line)")
        }
        let name = String(parts[0])
        guard type[name] == nil, name == currentFamily else {
          throw Failure(description: "misplaced TYPE for \(name)")
        }
        type[name] = String(parts[1])
      } else {
        let sample = try Self.parseSample(line)
        guard let family = currentFamily, type[family] != nil else {
          throw Failure(description: "sample before its TYPE: \(line)")
        }
        let belongs =
          sample.name == family
          || (type[family] == "summary" && [family + "_sum", family + "_count"].contains(sample.name))
        guard belongs else { throw Failure(description: "\(sample.name) is outside family \(family)") }
        samples.append(sample)
      }
    }
  }

  private static func requireName(_ name: String) throws {
    guard name.wholeMatch(of: /[a-zA-Z_:][a-zA-Z0-9_:]*/) != nil else {
      throw Failure(description: "bad name \(name)")
    }
  }

  private static func unescape(_ text: String, quote: Bool) throws -> String {
    var output = ""
    var iterator = text.makeIterator()
    while let character = iterator.next() {
      guard character == "\\" else {
        output.append(character)
        continue
      }
      switch iterator.next() {
      case "\\": output.append("\\")
      case "n": output.append("\n")
      case "\"" where quote: output.append("\"")
      default: throw Failure(description: "bad escape in \(text)")
      }
    }
    return output
  }

  private static func parseSample(_ line: Substring) throws -> Sample {
    var rest = line
    let name = String(rest.prefix { $0 != "{" && $0 != " " })
    try requireName(name)
    rest = rest.dropFirst(name.count)
    var labels: [String: String] = [:]
    if rest.first == "{" {
      rest = rest.dropFirst()
      while rest.first != "}" {
        let label = String(rest.prefix { $0 != "=" })
        try requireName(label)
        rest = rest.dropFirst(label.count)
        guard rest.hasPrefix("=\"") else {
          throw Failure(description: "label without a quoted value: \(line)")
        }
        rest = rest.dropFirst(2)
        var raw = ""
        while let character = rest.first, character != "\"" {
          raw.append(character)
          rest = rest.dropFirst()
          if character == "\\", let escaped = rest.first {
            raw.append(escaped)
            rest = rest.dropFirst()
          }
        }
        guard rest.first == "\"" else { throw Failure(description: "unterminated label value: \(line)") }
        rest = rest.dropFirst()
        guard labels[label] == nil else { throw Failure(description: "repeated label \(label)") }
        labels[label] = try unescape(raw, quote: true)
        if rest.first == "," { rest = rest.dropFirst() }
      }
      rest = rest.dropFirst()
    }
    guard rest.first == " " else { throw Failure(description: "no space before the value: \(line)") }
    let text = String(rest.dropFirst())
    let value: Double
    switch text {
    case "NaN": value = .nan
    case "+Inf": value = .infinity
    case "-Inf": value = -.infinity
    default:
      guard text.wholeMatch(of: /-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?/) != nil, let parsed = Double(text)
      else {
        throw Failure(description: "bad value \(text)")
      }
      value = parsed
    }
    return Sample(name: name, labels: labels, value: value)
  }
}

private func snapshot(_ families: [MetricsSnapshot.Family]) -> MetricsSnapshot {
  MetricsSnapshot(
    process: .init(role: .coordinator, nodeID: nil, version: "0.0.0", startedAt: 1, collectedAt: 2),
    families: families)
}

@Suite(.timeLimit(.minutes(1)))
struct PrometheusTextEncoderTests {
  @Test(.timeLimit(.minutes(1)), .diagRecorded) func labelValuesEscapeBackslashQuoteAndNewline() throws {
    let awkward = "back\\slash \"quoted\" line\nbreak"
    let text = PrometheusTextEncoder.encode(
      snapshot([
        .init(
          name: "cerebryte_x_total", type: .counter, help: "h", unit: nil,
          samples: [.init(labels: ["reason": awkward], value: 1)])
      ]))
    #expect(text.contains(#"cerebryte_x_total{reason="back\\slash \"quoted\" line\nbreak"} 1"#))
    let parsed = try ParsedExposition(parsing: text)
    #expect(parsed.samples.first?.labels["reason"] == awkward)
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func helpEscapesBackslashAndNewlineButNotQuotes() throws {
    let text = PrometheusTextEncoder.encode(
      snapshot([.init(name: "cerebryte_x", type: .gauge, help: "a \\ b\nc \"d\"", unit: nil, samples: [])]))
    #expect(text.contains(#"# HELP cerebryte_x a \\ b\nc "d""#))
    #expect(try ParsedExposition(parsing: text).help["cerebryte_x"] == "a \\ b\nc \"d\"")
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func eachFamilyHasOneHelpThenOneTypeThenItsSamples() throws {
    let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 100)
    registry.increment(
      MetricCatalogue.queueRejectionsTotal,
      labels: [LabelValue(OperationLabel.submitJob), LabelValue(Reason.expired)])
    registry.increment(
      MetricCatalogue.queueRejectionsTotal,
      labels: [LabelValue(OperationLabel.listJobs), LabelValue(Reason.expired)])
    registry.set(MetricCatalogue.sessionsActive, to: 3)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.25)
    let text = PrometheusTextEncoder.encode(registry.snapshot(collectedAt: 200))
    let parsed = try ParsedExposition(parsing: text)
    #expect(parsed.order.count == Set(parsed.order).count)
    #expect(Set(parsed.order) == Set(parsed.type.keys))
    #expect(parsed.type["cerebryte_queue_rejections_total"] == "counter")
    #expect(parsed.type["cerebryte_sessions_active"] == "gauge")
    #expect(parsed.type["cerebryte_handshake_seconds"] == "summary")
    #expect(text.components(separatedBy: "# HELP cerebryte_queue_rejections_total").count == 2)
    #expect(parsed.samples.filter { $0.name == "cerebryte_queue_rejections_total" }.count == 2)
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func aSummaryWritesItsSumAndCountWithoutBuckets() throws {
    let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 0.5)
    registry.observe(MetricCatalogue.handshakeSeconds, seconds: 1.5)
    let text = PrometheusTextEncoder.encode(registry.snapshot(collectedAt: 1))
    #expect(text.contains("cerebryte_handshake_seconds_sum 2\n"))
    #expect(text.contains("cerebryte_handshake_seconds_count 2\n"))
    #expect(!text.contains("_bucket"))
    #expect(!text.contains("quantile"))
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func familiesAndSamplesComeOutInAStableOrder() throws {
    let registry = MetricRegistry(role: .coordinator, nodeID: nil, startedAt: 0)
    for band in [BandLabel.batch, .urgent, .ci] {
      registry.set(MetricCatalogue.queueOldestWaitSeconds, to: 1, labels: [LabelValue(band)])
    }
    registry.set(MetricCatalogue.sessionsActive, to: 1)
    let first = PrometheusTextEncoder.encode(registry.snapshot(collectedAt: 1))
    #expect(first == PrometheusTextEncoder.encode(registry.snapshot(collectedAt: 1)))
    let names = try ParsedExposition(parsing: first).order
    #expect(names == names.sorted())
    let bands = try ParsedExposition(parsing: first).samples.compactMap { $0.labels["band"] }
    #expect(bands == ["batch", "ci", "urgent"])
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func valuesAreWrittenAsTheFormatReadsThem() throws {
    #expect(PrometheusTextEncoder.formatValue(.nan) == "NaN")
    #expect(PrometheusTextEncoder.formatValue(.infinity) == "+Inf")
    #expect(PrometheusTextEncoder.formatValue(-.infinity) == "-Inf")
    #expect(PrometheusTextEncoder.formatValue(0) == "0")
    #expect(PrometheusTextEncoder.formatValue(42) == "42")
    #expect(PrometheusTextEncoder.formatValue(-7) == "-7")
    #expect(PrometheusTextEncoder.formatValue(0.5) == "0.5")
    #expect(PrometheusTextEncoder.formatValue(1_700_000_000.25) == "1700000000.25")
    #expect(PrometheusTextEncoder.formatValue(-0.0) == "0")
    #expect(PrometheusTextEncoder.formatValue(999_999_999_999_999) == "999999999999999")
    #expect(PrometheusTextEncoder.formatValue(-999_999_999_999_999) == "-999999999999999")
    for boundary in [1e15, -1e15, 1e15.nextDown, 1e15.nextUp] as [Double] {
      #expect(Double(PrometheusTextEncoder.formatValue(boundary)) == boundary)
    }
    for value in [1e20, 1e-7, 123_456_789_012_345_680] as [Double] {
      let written = PrometheusTextEncoder.formatValue(value)
      #expect(Double(written) == value, "\(written)")
    }
    let text = PrometheusTextEncoder.encode(
      snapshot([
        .init(
          name: "cerebryte_x", type: .gauge, help: "h", unit: nil,
          samples: [
            .init(labels: ["a": "1"], value: .nan), .init(labels: ["a": "2"], value: .infinity),
            .init(labels: ["a": "3"], value: -.infinity),
          ])
      ]))
    let parsed = try ParsedExposition(parsing: text)
    #expect(parsed.samples.count == 3)
    #expect(parsed.samples[0].value.isNaN)
    #expect(parsed.samples[1].value == .infinity)
    #expect(parsed.samples[2].value == -.infinity)
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func aCompleteRegistryParsesUnderTheGrammar() throws {
    let registry = MetricRegistry(role: .worker, nodeID: MetricNodeID("worker-1"), startedAt: 1_700_000_000)
    registry.increment(
      MetricCatalogue.workerOffersTotal,
      labels: [LabelValue(OfferResult.refused), LabelValue(Reason.overCapacity)])
    registry.set(MetricCatalogue.workerAttemptsRunning, to: 2)
    registry.set(
      MetricCatalogue.nodeHeartbeatAgeSeconds, to: 1.5,
      labels: [LabelValue(node: try #require(MetricNodeID("worker-1")))])
    let text = PrometheusTextEncoder.encode(registry.snapshot(collectedAt: 1_700_000_100))
    let parsed = try ParsedExposition(parsing: text)
    #expect(
      parsed.samples.contains { $0.name == "cerebryte_start_time_seconds" && $0.value == 1_700_000_000 })
    #expect(parsed.samples.contains { $0.name == "cerebryte_build_info" && $0.labels["version"] != nil })
    #expect(parsed.samples.contains { $0.name == "cerebryte_metrics_series" })
  }

  @Test(.timeLimit(.minutes(1)), .diagRecorded) func anEmptySnapshotIsEmptyText() {
    #expect(PrometheusTextEncoder.encode(snapshot([])).isEmpty)
  }
}

/// Writes a snapshot in the Prometheus text exposition format, version 0.0.4
/// (`text/plain; version=0.0.4`). OpenMetrics is not emitted.
public enum PrometheusTextEncoder {
  public static let contentType = "text/plain; version=0.0.4; charset=utf-8"

  /// One `HELP` and one `TYPE` line per family, then its samples. Families are ordered by name, samples by
  /// their labels and labels by name, so the same snapshot always gives the same bytes.
  public static func encode(_ snapshot: MetricsSnapshot) -> String {
    var lines: [String] = []
    for family in snapshot.families.sorted(by: { $0.name < $1.name }) {
      lines.append("# HELP \(family.name) \(escapeHelp(family.help))")
      lines.append("# TYPE \(family.name) \(family.type.rawValue)")
      let samples = family.samples.map { (labels: renderLabels($0.labels), sample: $0) }
        .sorted { $0.labels < $1.labels }
      for (labels, sample) in samples {
        if let count = sample.count, let sum = sample.sum {
          lines.append("\(family.name)_sum\(labels) \(formatValue(sum))")
          lines.append("\(family.name)_count\(labels) \(count)")
        } else if let value = sample.value {
          lines.append("\(family.name)\(labels) \(formatValue(value))")
        }
      }
    }
    return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
  }

  /// A value as the format reads it: `NaN`, `+Inf`, `-Inf`, an integer without a fraction, or the shortest
  /// decimal that reads back the same.
  static func formatValue(_ value: Double) -> String {
    if value.isNaN { return "NaN" }
    if value.isInfinite { return value < 0 ? "-Inf" : "+Inf" }
    if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
    return "\(value)"
  }

  private static func renderLabels(_ labels: [String: String]) -> String {
    guard !labels.isEmpty else { return "" }
    let pairs = labels.sorted { $0.key < $1.key }.map { "\($0.key)=\"\(escapeLabelValue($0.value))\"" }
    return "{" + pairs.joined(separator: ",") + "}"
  }

  /// Backslash and line feed.
  static func escapeHelp(_ text: String) -> String {
    text.replacing("\\", with: "\\\\").replacing("\n", with: "\\n")
  }

  /// Backslash, double quote and line feed.
  static func escapeLabelValue(_ text: String) -> String {
    text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"").replacing("\n", with: "\\n")
  }
}

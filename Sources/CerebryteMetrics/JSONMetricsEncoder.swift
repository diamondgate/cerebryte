import Foundation

/// Writes a snapshot as JSON: `process` and `families`, each family with its name, type, help, unit and samples.
public enum JSONMetricsEncoder {
  /// Sorted keys, so the same snapshot always gives the same bytes. Throws for a value that is not finite.
  public static func encode(_ snapshot: MetricsSnapshot) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(snapshot)
  }
}

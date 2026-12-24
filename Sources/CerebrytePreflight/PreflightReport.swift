import Foundation

/// Every check's result, as text or as JSON of a stable schema (docs/cli.md, "Node preflight").
public struct PreflightReport: Equatable, Sendable {
  /// The JSON report's schema: raised for any change to its keys or to the values they take.
  public static let schemaVersion = 1

  public let macOSVersion: MacOSVersionCheck
  public let networkTime: NetworkTimeCheck
  public let clockOffset: ClockOffsetCheck

  /// Each check's name, status and message, in the order they run.
  public var results: [(name: PreflightCheckName, status: PreflightStatus, message: String)] {
    [
      (.macOSVersion, macOSVersion.status, macOSVersion.message),
      (.networkTime, networkTime.status, networkTime.message),
      (.clockOffset, clockOffset.status, clockOffset.message),
    ]
  }

  /// The most severe check's status.
  public var status: PreflightStatus { results.map(\.status).max() ?? .pass }

  /// The checks that failed, in order.
  public var failed: [PreflightCheckName] { results.filter { $0.status == .fail }.map(\.name) }

  /// 1 when a check failed, else 0: one that warns, or is unknown, does not fail the command.
  public var exitCode: Int32 { failed.isEmpty ? 0 : 1 }

  /// A line for each check, `<name>: <status>: <message>`, then `preflight: <status>`, with the failed checks.
  public var text: String {
    let lines = results.map { "\($0.name.rawValue): \($0.status.rawValue): \($0.message)" }
    let failedNames = failed.isEmpty ? "" : " (\(failed.map(\.rawValue).joined(separator: ", ")))"
    return (lines + ["preflight: \(status.rawValue)\(failedNames)"]).joined(separator: "\n") + "\n"
  }

  /// The report as one JSON object, its keys sorted, every key present, null where a value is not known.
  public func json() throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return String(decoding: try encoder.encode(Document(self)), as: UTF8.self)
  }
}

/// The JSON report. Its keys are the schema docs/cli.md describes.
private struct Document: Encodable {
  let report: PreflightReport

  init(_ report: PreflightReport) { self.report = report }

  private enum Keys: String, CodingKey {
    case schemaVersion = "schema_version"
    case status, checks
    case name, message, version, setting, source
    case minimumMajorVersion = "minimum_major_version"
    case sourceFrom = "source_from"
    case offsetMicroseconds = "offset_microseconds"
    case boundMicroseconds = "bound_microseconds"
    case warnMilliseconds = "warn_milliseconds"
    case refuseMilliseconds = "refuse_milliseconds"
  }

  func encode(to encoder: any Encoder) throws {
    var document = encoder.container(keyedBy: Keys.self)
    try document.encode(PreflightReport.schemaVersion, forKey: .schemaVersion)
    try document.encode(report.status.rawValue, forKey: .status)
    var checks = document.nestedUnkeyedContainer(forKey: .checks)
    for result in report.results {
      var check = checks.nestedContainer(keyedBy: Keys.self)
      try check.encode(result.name.rawValue, forKey: .name)
      try check.encode(result.status.rawValue, forKey: .status)
      try check.encode(result.message, forKey: .message)
      switch result.name {
      case .macOSVersion:
        try check.encode(report.macOSVersion.version.description, forKey: .version)
        try check.encode(MacOSVersionCheck.minimumMajorVersion, forKey: .minimumMajorVersion)
      case .networkTime:
        let setting: String? =
          switch report.networkTime.setting {
          case .on: "on"
          case .off: "off"
          case .needsAdministrator, .unreadable: nil
          }
        try check.encode(setting, forKey: .setting)
      case .clockOffset:
        let offset = report.clockOffset
        try check.encode(offset.server.host, forKey: .source)
        try check.encode(offset.origin.rawValue, forKey: .sourceFrom)
        try check.encode(offset.measurement?.offsetMicroseconds, forKey: .offsetMicroseconds)
        try check.encode(offset.measurement?.boundMicroseconds, forKey: .boundMicroseconds)
        try check.encode(offset.warnMilliseconds, forKey: .warnMilliseconds)
        try check.encode(offset.refuseMilliseconds, forKey: .refuseMilliseconds)
      }
    }
  }
}
